// UserDO: one per account (`sub`). Keeps the list of host IDs linked to the account.

import { DurableObject } from "cloudflare:workers";
import { Env } from "./session";
import { isHostID, isPlainObject } from "./util";

const MAX_HOSTS = 32;
const KEY = "hosts";

export class UserDO extends DurableObject<Env> {
  private async list(): Promise<string[]> {
    return (await this.ctx.storage.get<string[]>(KEY)) ?? [];
  }

  override async fetch(request: Request): Promise<Response> {
    const url = new URL(request.url);
    if (request.method === "GET" && url.pathname === "/list") {
      return Response.json({ hosts: await this.list() });
    }
    if (request.method !== "POST") return new Response(null, { status: 405 });
    let body: unknown;
    try {
      body = await request.json();
    } catch {
      return new Response(null, { status: 400 });
    }
    if (!isPlainObject(body) || !isHostID(body.id)) return new Response(null, { status: 400 });
    const id = body.id;
    const hosts = await this.list();
    if (url.pathname === "/add") {
      if (hosts.includes(id)) return new Response(null, { status: 204 });
      if (hosts.length >= MAX_HOSTS) return new Response(null, { status: 409 });
      hosts.push(id);
      await this.ctx.storage.put(KEY, hosts);
      return new Response(null, { status: 204 });
    }
    if (url.pathname === "/remove") {
      const i = hosts.indexOf(id);
      if (i < 0) return new Response(null, { status: 404 });
      hosts.splice(i, 1);
      if (hosts.length === 0) await this.ctx.storage.deleteAll();
      else await this.ctx.storage.put(KEY, hosts);
      return new Response(null, { status: 204 });
    }
    return new Response(null, { status: 404 });
  }
}
