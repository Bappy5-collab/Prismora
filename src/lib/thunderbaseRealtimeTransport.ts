"use client";

import { getThunderbaseConfig } from "./thunderbaseConfig";

/** Adds Thunderbase's project reference to the WebSocket path used by Realtime. */
export class ThunderbaseWebSocket extends WebSocket {
  constructor(address: string | URL, protocols?: string | string[]) {
    const { url, projectRef, isThunderbase } = getThunderbaseConfig();
    const target = new URL(String(address));

    if (isThunderbase && projectRef && target.origin === new URL(url).origin) {
      const match = target.pathname.match(/^\/realtime\/v1(?=\/|$)(.*)$/);
      if (match && !match[1].startsWith(`/${projectRef}/`)) {
        target.pathname = `/realtime/v1/${projectRef}${match[1]}`;
      }
    }

    super(target, protocols);
  }
}
