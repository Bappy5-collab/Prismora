# Thunderbase migration

Prismora's database and authentication clients are configured to use the
Thunderbase project endpoint. Google sign-in starts from a server route so the
PKCE verifier cookie is set on the Thunderbase app response, then the callback
route exchanges the one-time code for an app session.

## 1. Configure the app

Copy `.env.local.example` to `.env.local`, then set these values from the
Thunderbase project's API settings:

- `NEXT_PUBLIC_THUNDERBASE_URL=https://app.thunderbase.io`
- `NEXT_PUBLIC_THUNDERBASE_PROJECT_REF=p_vatsmlfnfggq`
- `NEXT_PUBLIC_THUNDERBASE_ANON_KEY` to the project's public key
- `THUNDERBASE_SERVICE_ROLE_KEY` to its server-only privileged key
- `NEXT_PUBLIC_SITE_URL=https://prismora.thunderbase.dev`

The project reference is the `p_...` segment in the Google callback address.
Keep the service key private and out of client-side code.
The local ignored `.env` already has the Thunderbase settings. The production
deployment still needs the Thunderbase variables saved in its environment.

## 2. Configure Google sign-in

In Thunderbase **Authentication → Sign in / Providers → Google**, save the
Google Cloud OAuth client ID and secret. Use this exact Google redirect URI:

`https://app.thunderbase.io/auth/v1/p_vatsmlfnfggq/callback`

The Google provider is enabled and **Allow new users to sign up** is enabled
in the `prismora` project. Keep email confirmation enabled. These app callbacks
are now saved in Thunderbase's allowed redirect addresses:

- `https://prismora.thunderbase.dev/auth/callback`
- `https://prismora-nu.vercel.app/auth/callback`
- `http://localhost:3000/auth/callback`

The app callback allowed address is `https://prismora.thunderbase.dev/auth/callback`;
the local development callback is `http://localhost:3000/auth/callback`. Set
the Thunderbase variables and the production `NEXT_PUBLIC_SITE_URL` from step 1
in the Thunderbase app's runtime/build environment, then redeploy after code
changes so the browser bundle and server routes use the same public app origin
and Thunderbase project.

## 3. Create the current Prismora schema

[`supabase/thunderbase_setup.sql`](./supabase/thunderbase_setup.sql) has been run
in the Thunderbase SQL Editor. It combines the base schema, the full
reconciliation migration, and the onboarding migration. The 15 app tables,
enums, functions, triggers, indexes and RLS policies are now present. The SQL
does not create Realtime publication entries. The `public-images` public bucket
and `task-attachments` private bucket have been created in Thunderbase Storage.

The target contains an unrelated `test` table as well. Applying the schema did
not copy records from the source database.

## 4. Existing data

The user confirmed that old source records, auth users and files are not needed.
This setup therefore applies the schema only. The two target buckets are empty;
new uploads will be stored there:

- `public-images` is public for avatars and workspace logos.
- `task-attachments` is private for task files.

Configure the app's 5 MB and 10 MB upload limits before relying on uploads.

Keep connection strings and service keys in ignored local environment files;
never commit them. Once source access is restored and a target import path is
available, records and files can be copied and checked against source row counts.
