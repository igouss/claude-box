// claude-box on Restate. ClaudeBox is one virtual object per box, keyed by the box's name: Restate
// runs its exclusive handlers one at a time, so a box takes one prompt at a time and the next waits
// in line, and it remembers the box's environment, directory and conversation. Workspace, Patterns
// and Solve build task-independent workflows on top of it; BoxLog takes what boxes report.
//
// This endpoint runs commands and agents on the machine it is on. It listens on loopback unless
// CLAUDE_BOX_LISTEN says otherwise; whoever can reach it, or the Restate ingress in front of it, can
// run anything as this user.

import * as http2 from "node:http2";
import * as restate from "@restatedev/restate-sdk";
import { boxLog } from "./box-log.js";
import { claudeBox } from "./claude-box-object.js";
import { patterns } from "./patterns.js";
import { solve } from "./solve.js";
import { workspace } from "./workspace.js";

// CLAUDE_BOX_LISTEN is "host:port" or a bare port (then loopback). The SDK's own listen() cannot bind
// a host, so the HTTP/2 server is made here.
const listen: string = process.env.CLAUDE_BOX_LISTEN ?? "9081";
const separator: number = listen.lastIndexOf(":");
const host: string = separator > 0 ? listen.slice(0, separator) : "127.0.0.1";
const port: number = Number.parseInt(separator > 0 ? listen.slice(separator + 1) : listen, 10);
if (Number.isNaN(port)) {
  throw new Error(`CLAUDE_BOX_LISTEN ${JSON.stringify(listen)} — expected "port" or "host:port"`);
}
const server: http2.Http2Server = http2.createServer(
  restate.endpoint().bind(claudeBox).bind(boxLog).bind(workspace).bind(patterns).bind(solve).http2Handler()
);
server.listen(port, host);
