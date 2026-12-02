# Cua Driver (desktop computer use)

[Cua Driver](https://github.com/trycua/cua) is a computer-use MCP server: it
lets the agent take screenshots of your desktop and click, type and scroll in
native apps on Windows, Linux and macOS. It runs on your computer as the stdio
server `cua-driver mcp`.

## Install

Install `cua-driver` by following the instructions in the
[cua repository](https://github.com/trycua/cua), and make sure the
`cua-driver` command is on your `PATH`: start Prime Agent from a terminal that
finds it.

## Connect

Open `/mcp`, search for **Cua Driver**, and press Enter. While `cua-driver` is
not on your `PATH` the card reads "Requires setup" and points to the cua
repository; once it is installed, Enter connects it in one step: no login, no
key. Prime Agent adds this entry to the global `mcpServers` in
`settings.json`:

```json
{
  "mcpServers": {
    "cua": { "type": "stdio", "command": "cua-driver", "args": ["mcp"] }
  }
}
```

You can also write that entry yourself, or run
`prime-agent mcp add cua -- cua-driver mcp`.

## What the agent gets

New sessions (`/new`) start the server and turn each tool it lists into a
kernel function named `cua/<tool>`. The agent can list
them with their input schemas:

```scheme
(mcp-list "cua")
```

## Safety

Cua Driver controls your real desktop: anything the agent clicks or types
happens in your apps, with your accounts. Nothing runs until you connect it;
connect it only when you want the agent to operate your computer, and watch it
while it does.

## Disconnect

Run `prime-agent mcp remove cua` (or delete the `cua` entry from
`mcpServers`). New sessions no longer start the server.

Sessions that use the server count those uses in the
`mcp_cua_driver_use_count` telemetry counter; tool names, arguments and
screen content are never recorded.
