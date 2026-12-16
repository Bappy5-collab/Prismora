-- Thunderbase setup: base schema + current app migrations 0008 and 0009.
-- Applied in the Thunderbase SQL Editor. Safe to re-run for schema updates.

-- ============================================================================
-- Prismora — PostgreSQL app schema
-- ----------------------------------------------------------------------------
-- Multi-tenant project management. Isolation boundary = workspace.
--
-- Design notes
--  * `profiles` mirrors auth identity fields and is created by app auth routes.
--  * Tenancy is enforced by RLS on every table using SECURITY DEFINER helper
--    functions. The helpers break the policy<->workspace_members recursion that
--    naive "EXISTS (select from workspace_members ...)" policies cause.
--  * Every child row carries `workspace_id` so a single membership check covers
--    projects, tasks and notifications without multi-hop joins inside policies.
-- ============================================================================

-- Needed for gen_random_uuid()
create extension if not exists "pgcrypto";

-- ----------------------------------------------------------------------------
-- ENUMS
-- ----------------------------------------------------------------------------
do $$ begin
  create type task_status as enum ('todo', 'in_progress', 'done');
exception when duplicate_object then null; end $$;

do $$ begin
  create type task_priority as enum ('low', 'medium', 'high');
exception when duplicate_object then null; end $$;

do $$ begin
  create type member_role as enum ('owner', 'admin', 'member');
exception when duplicate_object then null; end $$;

do $$ begin
  create type invite_status as enum ('pending', 'accepted');
exception when duplicate_object then null; end $$;

do $$ begin
  create type project_status as enum ('active', 'on_hold', 'completed', 'archived');
exception when duplicate_object then null; end $$;

-- ============================================================================
-- TABLES
-- ============================================================================

-- profiles : application-level auth profile ---------------------------------
create table if not exists public.profiles (
  -- Auth is managed by Thunderbase; avoid references to its protected users table.
  id          uuid primary key,
  email       text not null,
  full_name   text,
  avatar_url  text,
  created_at  timestamptz not null default now()
);

-- workspaces : the tenant boundary ------------------------------------------
create table if not exists public.workspaces (
  id          uuid primary key default gen_random_uuid(),
  name        text not null check (char_length(name) between 1 and 80),
  slug        text not null unique,
  description text,
  logo_url    text,
  owner_id    uuid not null references public.profiles (id) on delete cascade,
  created_at  timestamptz not null default now()
);

-- workspace_members : membership + role -------------------------------------
create table if not exists public.workspace_members (
  id            uuid primary key default gen_random_uuid(),
  workspace_id  uuid not null references public.workspaces (id) on delete cascade,
  user_id       uuid references public.profiles (id) on delete cascade,
  invited_email text not null,
  role          member_role not null default 'member',
  status        invite_status not null default 'pending',
  created_at    timestamptz not null default now(),
  unique (workspace_id, invited_email)
);

create index if not exists idx_members_workspace on public.workspace_members (workspace_id);
create index if not exists idx_members_user on public.workspace_members (user_id);

-- projects ------------------------------------------------------------------
create table if not exists public.projects (
  id            uuid primary key default gen_random_uuid(),
  workspace_id  uuid not null references public.workspaces (id) on delete cascade,
  name          text not null check (char_length(name) between 1 and 120),
  description   text,
  status        project_status not null default 'active',
  created_by    uuid not null references public.profiles (id),
  created_at    timestamptz not null default now()
);

create index if not exists idx_projects_workspace on public.projects (workspace_id);

-- tasks ---------------------------------------------------------------------
create table if not exists public.tasks (
  id             uuid primary key default gen_random_uuid(),
  workspace_id   uuid not null references public.workspaces (id) on delete cascade,
  project_id     uuid not null references public.projects (id) on delete cascade,
  title          text not null check (char_length(title) between 1 and 200),
  description    text,
  status         task_status not null default 'todo',
  priority       task_priority not null default 'medium',
  assignee_id    uuid references public.profiles (id) on delete set null,
  estimated_time text,
  due_date       timestamptz,
  created_by     uuid not null references public.profiles (id),
  created_at     timestamptz not null default now(),
  updated_at     timestamptz not null default now()
);

create index if not exists idx_tasks_workspace on public.tasks (workspace_id);
create index if not exists idx_tasks_project on public.tasks (project_id);
create index if not exists idx_tasks_assignee on public.tasks (assignee_id);
create index if not exists idx_tasks_workspace_due on public.tasks (workspace_id, due_date);

-- notifications -------------------------------------------------------------
create table if not exists public.notifications (
  id            uuid primary key default gen_random_uuid(),
  workspace_id  uuid not null references public.workspaces (id) on delete cascade,
  user_id       uuid not null references public.profiles (id) on delete cascade,
  title         text not null,
  body          text,
  read          boolean not null default false,
  created_at    timestamptz not null default now()
);

create index if not exists idx_notifications_user on public.notifications (user_id, read);
-- The app lists notifications filtered by workspace (RLS also pins user_id):
create index if not exists idx_notifications_workspace_user
  on public.notifications (workspace_id, user_id);

-- ============================================================================
-- HELPER FUNCTIONS (SECURITY DEFINER) — break RLS recursion
-- ----------------------------------------------------------------------------
-- These run as the table owner, so SELECTs inside them are NOT re-filtered by
-- RLS. Policies call them instead of selecting from workspace_members directly.
-- ============================================================================

create or replace function public.is_workspace_member(ws_id uuid)
returns boolean
language sql
security definer
set search_path = public
stable
as $$
  select exists (
    select 1
    from public.workspace_members m
    where m.workspace_id = ws_id
      and m.user_id = auth.uid()
      and m.status = 'accepted'
  );
$$;

create or replace function public.is_workspace_admin(ws_id uuid)
returns boolean
language sql
security definer
set search_path = public
stable
as $$
  select exists (
    select 1
    from public.workspace_members m
    where m.workspace_id = ws_id
      and m.user_id = auth.uid()
      and m.status = 'accepted'
      and m.role in ('owner', 'admin')
  );
$$;

-- ============================================================================
-- TRIGGERS
-- ============================================================================

-- App auth routes create a profile after confirmation or OAuth sign-in.

-- When a workspace is created, add the owner as an accepted member.
create or replace function public.handle_new_workspace()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  owner_email text;
begin
  select email into owner_email from public.profiles where id = new.owner_id;
  insert into public.workspace_members (workspace_id, user_id, invited_email, role, status)
  values (new.id, new.owner_id, coalesce(owner_email, ''), 'owner', 'accepted')
  on conflict (workspace_id, invited_email) do nothing;
  return new;
end;
$$;

drop trigger if exists on_workspace_created on public.workspaces;
create trigger on_workspace_created
  after insert on public.workspaces
  for each row execute function public.handle_new_workspace();

-- 3. Keep tasks.updated_at fresh.
create or replace function public.touch_updated_at()
returns trigger
language plpgsql
as $$
begin
  new.updated_at = now();
  return new;
end;
$$;

drop trigger if exists on_task_updated on public.tasks;
create trigger on_task_updated
  before update on public.tasks
  for each row execute function public.touch_updated_at();

-- ============================================================================
-- ROW LEVEL SECURITY
-- ============================================================================

alter table public.profiles          enable row level security;
alter table public.workspaces         enable row level security;
alter table public.workspace_members  enable row level security;
alter table public.projects           enable row level security;
alter table public.tasks              enable row level security;
alter table public.notifications      enable row level security;

-- ── profiles ────────────────────────────────────────────────────────────────
-- Any authenticated user can read profiles (needed to render assignee names);
-- a user may only modify their own.
drop policy if exists "profiles_select" on public.profiles;
create policy "profiles_select" on public.profiles
  for select to public using (auth.uid() is not null);

drop policy if exists "profiles_update_self" on public.profiles;
create policy "profiles_update_self" on public.profiles
  for update to public using (id = auth.uid()) with check (id = auth.uid());

-- ── workspaces ───────────────────────────────────────────────────────────────
drop policy if exists "workspaces_select_member" on public.workspaces;
create policy "workspaces_select_member" on public.workspaces
  for select to public
  using (public.is_workspace_member(id));

drop policy if exists "workspaces_insert_owner" on public.workspaces;
create policy "workspaces_insert_owner" on public.workspaces
  for insert to public
  with check (owner_id = auth.uid());

drop policy if exists "workspaces_update_admin" on public.workspaces;
create policy "workspaces_update_admin" on public.workspaces
  for update to public
  using (public.is_workspace_admin(id)) with check (public.is_workspace_admin(id));

drop policy if exists "workspaces_delete_owner" on public.workspaces;
create policy "workspaces_delete_owner" on public.workspaces
  for delete to public
  using (owner_id = auth.uid());

-- ── workspace_members ────────────────────────────────────────────────────────
-- A member can see the membership list of any workspace they belong to.
-- The helper function avoids self-recursion on this table.
drop policy if exists "members_select" on public.workspace_members;
create policy "members_select" on public.workspace_members
  for select to public
  using (
    user_id = auth.uid()
    or public.is_workspace_member(workspace_id)
  );

-- Only owners/admins can invite (insert) new members.
drop policy if exists "members_insert_admin" on public.workspace_members;
create policy "members_insert_admin" on public.workspace_members
  for insert to public
  with check (public.is_workspace_admin(workspace_id));

-- Invite acceptance is performed by the server-side admin route;
-- workspace admins may update membership roles directly.
drop policy if exists "members_update" on public.workspace_members;
create policy "members_update" on public.workspace_members
  for update to public
  using (public.is_workspace_admin(workspace_id))
  with check (public.is_workspace_admin(workspace_id));

drop policy if exists "members_delete_admin" on public.workspace_members;
create policy "members_delete_admin" on public.workspace_members
  for delete to public
  using (public.is_workspace_admin(workspace_id));

-- ── projects ────────────────────────────────────────────────────────────────
drop policy if exists "projects_select_member" on public.projects;
create policy "projects_select_member" on public.projects
  for select to public
  using (public.is_workspace_member(workspace_id));

drop policy if exists "projects_insert_member" on public.projects;
create policy "projects_insert_member" on public.projects
  for insert to public
  with check (public.is_workspace_member(workspace_id) and created_by = auth.uid());

drop policy if exists "projects_update_member" on public.projects;
create policy "projects_update_member" on public.projects
  for update to public
  using (public.is_workspace_member(workspace_id))
  with check (public.is_workspace_member(workspace_id));

drop policy if exists "projects_delete_admin" on public.projects;
create policy "projects_delete_admin" on public.projects
  for delete to public
  using (public.is_workspace_admin(workspace_id));

-- ── tasks ────────────────────────────────────────────────────────────────────
drop policy if exists "tasks_select_member" on public.tasks;
create policy "tasks_select_member" on public.tasks
  for select to public
  using (public.is_workspace_member(workspace_id));

drop policy if exists "tasks_insert_member" on public.tasks;
create policy "tasks_insert_member" on public.tasks
  for insert to public
  with check (public.is_workspace_member(workspace_id) and created_by = auth.uid());

drop policy if exists "tasks_update_member" on public.tasks;
create policy "tasks_update_member" on public.tasks
  for update to public
  using (public.is_workspace_member(workspace_id))
  with check (public.is_workspace_member(workspace_id));

drop policy if exists "tasks_delete_member" on public.tasks;
create policy "tasks_delete_member" on public.tasks
  for delete to public
  using (public.is_workspace_member(workspace_id));

-- ── notifications ────────────────────────────────────────────────────────────
-- A user only ever sees their own notifications.
drop policy if exists "notifications_select_own" on public.notifications;
create policy "notifications_select_own" on public.notifications
  for select to public
  using (user_id = auth.uid());

-- Any workspace member can create a notification targeted at another member
-- (e.g. "you were assigned a task").
drop policy if exists "notifications_insert_member" on public.notifications;
create policy "notifications_insert_member" on public.notifications
  for insert to public
  with check (public.is_workspace_member(workspace_id));

drop policy if exists "notifications_update_own" on public.notifications;
create policy "notifications_update_own" on public.notifications
  for update to public
  using (user_id = auth.uid()) with check (user_id = auth.uid());

drop policy if exists "notifications_delete_own" on public.notifications;
create policy "notifications_delete_own" on public.notifications
  for delete to public
  using (user_id = auth.uid());

-- ============================================================================
-- Prismora migration 0008 — SYNC ALL
-- ----------------------------------------------------------------------------
-- One-shot reconciliation that brings a database created from the original
-- schema.sql fully up to date. Folds in migrations 0002–0005 (columns + every
-- feature table + RBAC) and reloads the PostgREST schema cache at the end.
--
-- Fixes errors like:
--   "Could not find the 'status' column of 'projects' in the schema cache"
--   "Could not find the 'due_date' column of 'tasks' in the schema cache"
--   "Could not find the table 'public.task_dependencies' in the schema cache"
--
-- Fully idempotent (if-not-exists / drop-if-exists). Safe to run repeatedly in
-- the Thunderbase SQL editor.
-- ============================================================================

-- ─────────────────────────────────────────────────────────────────────────────
-- ENUMS
-- ─────────────────────────────────────────────────────────────────────────────
do $$ begin create type task_status   as enum ('todo','in_progress','done'); exception when duplicate_object then null; end $$;
do $$ begin create type task_priority as enum ('low','medium','high');       exception when duplicate_object then null; end $$;
do $$ begin create type member_role   as enum ('owner','admin','member');    exception when duplicate_object then null; end $$;
do $$ begin create type invite_status as enum ('pending','accepted');        exception when duplicate_object then null; end $$;
do $$ begin create type project_status as enum ('active','on_hold','completed','archived'); exception when duplicate_object then null; end $$;

-- RBAC 2.0 roles (0005). ADD VALUE is transaction-safe here because all policies
-- below compare role::text, never the new enum literals directly.
alter type member_role add value if not exists 'manager';
alter type member_role add value if not exists 'viewer';

-- ─────────────────────────────────────────────────────────────────────────────
-- COLUMN BACKFILLS (0002) — core tables created by schema.sql
-- ─────────────────────────────────────────────────────────────────────────────
alter table public.projects
  add column if not exists status project_status not null default 'active';

alter table public.tasks
  add column if not exists description    text,
  add column if not exists status         task_status   not null default 'todo',
  add column if not exists priority        task_priority not null default 'medium',
  add column if not exists assignee_id     uuid references public.profiles (id) on delete set null,
  add column if not exists estimated_time  text,
  add column if not exists due_date        timestamptz,
  add column if not exists updated_at      timestamptz   not null default now();

alter table public.workspaces
  add column if not exists description text,
  add column if not exists logo_url    text;

create index if not exists idx_tasks_workspace_due on public.tasks (workspace_id, due_date);

-- ─────────────────────────────────────────────────────────────────────────────
-- HELPER FUNCTIONS (security definer)
-- ─────────────────────────────────────────────────────────────────────────────
create or replace function public.touch_updated_at()
returns trigger language plpgsql as $$
begin new.updated_at = now(); return new; end;
$$;

create or replace function public.has_workspace_write(ws_id uuid)
returns boolean language sql security definer set search_path = public stable as $$
  select exists (
    select 1 from public.workspace_members m
    where m.workspace_id = ws_id
      and m.user_id = auth.uid()
      and m.status = 'accepted'
      and m.role::text <> 'viewer'
  );
$$;

-- tasks.updated_at trigger (needs the column added above)
drop trigger if exists on_task_updated on public.tasks;
create trigger on_task_updated
  before update on public.tasks
  for each row execute function public.touch_updated_at();

-- ═════════════════════════════════════════════════════════════════════════════
-- COLLAB TABLES (0003): activity_logs, task_comments, file_attachments,
--                       task_labels (+ links)
-- ═════════════════════════════════════════════════════════════════════════════
create table if not exists public.activity_logs (
  id           uuid primary key default gen_random_uuid(),
  workspace_id uuid not null references public.workspaces (id) on delete cascade,
  actor_id     uuid references public.profiles (id) on delete set null,
  action       text not null,
  entity_type  text,
  entity_id    uuid,
  summary      text not null,
  created_at   timestamptz not null default now()
);
create index if not exists idx_activity_workspace on public.activity_logs (workspace_id, created_at desc);

create table if not exists public.task_comments (
  id           uuid primary key default gen_random_uuid(),
  workspace_id uuid not null references public.workspaces (id) on delete cascade,
  task_id      uuid not null references public.tasks (id) on delete cascade,
  author_id    uuid not null references public.profiles (id) on delete cascade,
  body         text not null check (char_length(body) between 1 and 4000),
  created_at   timestamptz not null default now(),
  updated_at   timestamptz not null default now()
);
create index if not exists idx_comments_task on public.task_comments (task_id, created_at);
drop trigger if exists on_comment_updated on public.task_comments;
create trigger on_comment_updated
  before update on public.task_comments
  for each row execute function public.touch_updated_at();

create table if not exists public.file_attachments (
  id           uuid primary key default gen_random_uuid(),
  workspace_id uuid not null references public.workspaces (id) on delete cascade,
  task_id      uuid not null references public.tasks (id) on delete cascade,
  uploaded_by  uuid references public.profiles (id) on delete set null,
  name         text not null,
  path         text not null,
  mime_type    text,
  size         bigint,
  created_at   timestamptz not null default now()
);
create index if not exists idx_attachments_task on public.file_attachments (task_id, created_at);

create table if not exists public.task_labels (
  id           uuid primary key default gen_random_uuid(),
  workspace_id uuid not null references public.workspaces (id) on delete cascade,
  name         text not null check (char_length(name) between 1 and 40),
  created_at   timestamptz not null default now(),
  unique (workspace_id, name)
);
create index if not exists idx_labels_workspace on public.task_labels (workspace_id);

create table if not exists public.task_label_links (
  task_id      uuid not null references public.tasks (id) on delete cascade,
  label_id     uuid not null references public.task_labels (id) on delete cascade,
  workspace_id uuid not null references public.workspaces (id) on delete cascade,
  primary key (task_id, label_id)
);
create index if not exists idx_label_links_task on public.task_label_links (task_id);

-- ═════════════════════════════════════════════════════════════════════════════
-- POWER TABLES (0004): time_logs, task_dependencies, project_templates
-- ═════════════════════════════════════════════════════════════════════════════
create table if not exists public.time_logs (
  id               uuid primary key default gen_random_uuid(),
  workspace_id     uuid not null references public.workspaces (id) on delete cascade,
  task_id          uuid not null references public.tasks (id) on delete cascade,
  user_id          uuid not null references public.profiles (id) on delete cascade,
  started_at       timestamptz not null default now(),
  ended_at         timestamptz,
  duration_seconds integer,
  created_at       timestamptz not null default now()
);
create index if not exists idx_time_logs_workspace on public.time_logs (workspace_id, started_at desc);
create index if not exists idx_time_logs_user on public.time_logs (user_id, ended_at);
create index if not exists idx_time_logs_task on public.time_logs (task_id);

create table if not exists public.task_dependencies (
  id                 uuid primary key default gen_random_uuid(),
  workspace_id       uuid not null references public.workspaces (id) on delete cascade,
  task_id            uuid not null references public.tasks (id) on delete cascade,
  depends_on_task_id uuid not null references public.tasks (id) on delete cascade,
  created_at         timestamptz not null default now(),
  unique (task_id, depends_on_task_id),
  check (task_id <> depends_on_task_id)
);
create index if not exists idx_deps_task on public.task_dependencies (task_id);
create index if not exists idx_deps_blocker on public.task_dependencies (depends_on_task_id);
create index if not exists idx_deps_workspace on public.task_dependencies (workspace_id);

create table if not exists public.project_templates (
  id           uuid primary key default gen_random_uuid(),
  workspace_id uuid not null references public.workspaces (id) on delete cascade,
  name         text not null check (char_length(name) between 1 and 120),
  description  text,
  tasks        jsonb not null default '[]'::jsonb,
  created_by   uuid references public.profiles (id) on delete set null,
  created_at   timestamptz not null default now()
);
create index if not exists idx_templates_workspace on public.project_templates (workspace_id);

-- ═════════════════════════════════════════════════════════════════════════════
-- AUDIT TABLE (0005)
-- ═════════════════════════════════════════════════════════════════════════════
create table if not exists public.audit_logs (
  id           uuid primary key default gen_random_uuid(),
  workspace_id uuid not null references public.workspaces (id) on delete cascade,
  user_id      uuid references public.profiles (id) on delete set null,
  action       text not null,
  entity_type  text,
  entity_id    uuid,
  metadata     jsonb not null default '{}'::jsonb,
  created_at   timestamptz not null default now()
);
create index if not exists idx_audit_workspace on public.audit_logs (workspace_id, created_at desc);

-- ═════════════════════════════════════════════════════════════════════════════
-- ROW LEVEL SECURITY
-- ═════════════════════════════════════════════════════════════════════════════
alter table public.activity_logs     enable row level security;
alter table public.task_comments      enable row level security;
alter table public.file_attachments   enable row level security;
alter table public.task_labels         enable row level security;
alter table public.task_label_links    enable row level security;
alter table public.time_logs          enable row level security;
alter table public.task_dependencies   enable row level security;
alter table public.project_templates    enable row level security;
alter table public.audit_logs         enable row level security;

-- activity_logs
drop policy if exists "activity_select" on public.activity_logs;
create policy "activity_select" on public.activity_logs
  for select to public using (public.is_workspace_member(workspace_id));
drop policy if exists "activity_insert" on public.activity_logs;
create policy "activity_insert" on public.activity_logs
  for insert to public with check (public.is_workspace_member(workspace_id));

-- task_comments  (insert gated on non-viewer per 0005)
drop policy if exists "comments_select" on public.task_comments;
create policy "comments_select" on public.task_comments
  for select to public using (public.is_workspace_member(workspace_id));
drop policy if exists "comments_insert" on public.task_comments;
create policy "comments_insert" on public.task_comments
  for insert to public
  with check (public.has_workspace_write(workspace_id) and author_id = auth.uid());
drop policy if exists "comments_update_own" on public.task_comments;
create policy "comments_update_own" on public.task_comments
  for update to public using (author_id = auth.uid()) with check (author_id = auth.uid());
drop policy if exists "comments_delete_own" on public.task_comments;
create policy "comments_delete_own" on public.task_comments
  for delete to public using (author_id = auth.uid() or public.is_workspace_admin(workspace_id));

-- file_attachments
drop policy if exists "attachments_select" on public.file_attachments;
create policy "attachments_select" on public.file_attachments
  for select to public using (public.is_workspace_member(workspace_id));
drop policy if exists "attachments_insert" on public.file_attachments;
create policy "attachments_insert" on public.file_attachments
  for insert to public with check (public.has_workspace_write(workspace_id));
drop policy if exists "attachments_delete" on public.file_attachments;
create policy "attachments_delete" on public.file_attachments
  for delete to public using (uploaded_by = auth.uid() or public.is_workspace_admin(workspace_id));

-- task_labels
drop policy if exists "labels_select" on public.task_labels;
create policy "labels_select" on public.task_labels
  for select to public using (public.is_workspace_member(workspace_id));
drop policy if exists "labels_insert" on public.task_labels;
create policy "labels_insert" on public.task_labels
  for insert to public with check (public.has_workspace_write(workspace_id));
drop policy if exists "labels_delete" on public.task_labels;
create policy "labels_delete" on public.task_labels
  for delete to public using (public.is_workspace_member(workspace_id));

-- task_label_links
drop policy if exists "label_links_select" on public.task_label_links;
create policy "label_links_select" on public.task_label_links
  for select to public using (public.is_workspace_member(workspace_id));
drop policy if exists "label_links_insert" on public.task_label_links;
create policy "label_links_insert" on public.task_label_links
  for insert to public with check (public.has_workspace_write(workspace_id));
drop policy if exists "label_links_delete" on public.task_label_links;
create policy "label_links_delete" on public.task_label_links
  for delete to public using (public.is_workspace_member(workspace_id));

-- time_logs
drop policy if exists "time_select" on public.time_logs;
create policy "time_select" on public.time_logs
  for select to public using (public.is_workspace_member(workspace_id));
drop policy if exists "time_insert_own" on public.time_logs;
create policy "time_insert_own" on public.time_logs
  for insert to public
  with check (public.has_workspace_write(workspace_id) and user_id = auth.uid());
drop policy if exists "time_update_own" on public.time_logs;
create policy "time_update_own" on public.time_logs
  for update to public using (user_id = auth.uid()) with check (user_id = auth.uid());
drop policy if exists "time_delete_own" on public.time_logs;
create policy "time_delete_own" on public.time_logs
  for delete to public using (user_id = auth.uid() or public.is_workspace_admin(workspace_id));

-- task_dependencies
drop policy if exists "deps_select" on public.task_dependencies;
create policy "deps_select" on public.task_dependencies
  for select to public using (public.is_workspace_member(workspace_id));
drop policy if exists "deps_insert" on public.task_dependencies;
create policy "deps_insert" on public.task_dependencies
  for insert to public with check (public.has_workspace_write(workspace_id));
drop policy if exists "deps_delete" on public.task_dependencies;
create policy "deps_delete" on public.task_dependencies
  for delete to public using (public.is_workspace_member(workspace_id));

-- project_templates
drop policy if exists "templates_select" on public.project_templates;
create policy "templates_select" on public.project_templates
  for select to public using (public.is_workspace_member(workspace_id));
drop policy if exists "templates_insert" on public.project_templates;
create policy "templates_insert" on public.project_templates
  for insert to public
  with check (public.has_workspace_write(workspace_id) and created_by = auth.uid());
drop policy if exists "templates_delete" on public.project_templates;
create policy "templates_delete" on public.project_templates
  for delete to public using (public.is_workspace_admin(workspace_id) or created_by = auth.uid());

-- audit_logs
drop policy if exists "audit_select_admin" on public.audit_logs;
create policy "audit_select_admin" on public.audit_logs
  for select to public using (public.is_workspace_admin(workspace_id));
drop policy if exists "audit_insert_member" on public.audit_logs;
create policy "audit_insert_member" on public.audit_logs
  for insert to public with check (public.is_workspace_member(workspace_id));

-- projects / tasks write policies re-asserted for viewers (0005)
drop policy if exists "projects_insert_member" on public.projects;
create policy "projects_insert_member" on public.projects
  for insert to public
  with check (public.has_workspace_write(workspace_id) and created_by = auth.uid());
drop policy if exists "projects_update_member" on public.projects;
create policy "projects_update_member" on public.projects
  for update to public
  using (public.has_workspace_write(workspace_id))
  with check (public.has_workspace_write(workspace_id));

drop policy if exists "tasks_insert_member" on public.tasks;
create policy "tasks_insert_member" on public.tasks
  for insert to public
  with check (public.has_workspace_write(workspace_id) and created_by = auth.uid());
drop policy if exists "tasks_update_member" on public.tasks;
create policy "tasks_update_member" on public.tasks
  for update to public
  using (public.has_workspace_write(workspace_id))
  with check (public.has_workspace_write(workspace_id));
drop policy if exists "tasks_delete_member" on public.tasks;
create policy "tasks_delete_member" on public.tasks
  for delete to public
  using (public.has_workspace_write(workspace_id));

-- ═════════════════════════════════════════════════════════════════════════════
-- RELOAD POSTGREST SCHEMA CACHE — makes every change above visible immediately
-- ═════════════════════════════════════════════════════════════════════════════
notify pgrst, 'reload schema';


-- ============================================================================
-- Prismora migration 0009 — onboarding flag
-- ----------------------------------------------------------------------------
-- Adds profiles.onboarded so new users are routed through the onboarding wizard
-- exactly once. Existing users are marked onboarded so they are NOT interrupted.
-- Idempotent. Run in the Thunderbase SQL editor.
-- ============================================================================

alter table public.profiles
  add column if not exists onboarded boolean not null default false;

-- Anyone who already belongs to a workspace has effectively onboarded — don't
-- bounce existing users into the wizard.
update public.profiles p
set onboarded = true
where p.onboarded = false
  and exists (
    select 1 from public.workspace_members m
    where m.user_id = p.id and m.status = 'accepted'
  );

-- Reload PostgREST's schema cache so the new column is visible immediately.
notify pgrst, 'reload schema';

