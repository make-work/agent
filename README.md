# minibrain Agent

A native Mac app for running several coding agents at once. You see what each one is doing and which one needs you.

minibrain Agent is a fork of [RepoPrompt CE](https://github.com/repoprompt/repoprompt-ce), modified by Make Work Ltd. It keeps its own data and settings.

## Install

For Macs with Apple silicon, macOS 14 or later:

`brew install --cask make-work/tap/minibrain-agent`

Or [Download minibrain Agent for Mac](https://github.com/make-work/agent/releases/latest/download/Minibrain-Agent-arm64.dmg). The app is signed by Make Work Ltd and checked by Apple, and it checks for updates.

When you first open it, you can copy your workspaces and conversations from RepoPrompt CE. RepoPrompt CE stays as it is.

## What it does

- **Works with the coding agents you have:** Claude Code, Codex, OpenCode, Cursor, Grok Build, Antigravity and Devin.
- **Lets agents work together:** an agent can hand work to others and check on it, within the limits you set.
- **Gives agents the right files:** Context Builder finds the files that matter for a task, and you can check them before they are sent.
- **Keeps changes apart:** an agent can work in its own Git worktree.
- **Shows everything on one page:** with minibrain Map you see all your agents and answer them there.

## For developers

[How to build it from source](AGENTS.md#build-test--validate-narrowest-first), [the project's rules](CONTRIBUTING.md) and [the documentation](docs/).

## License

Apache 2.0. Original code by the RepoPrompt CE contributors; see [LICENSE](LICENSE) and [THIRD_PARTY_NOTICES](THIRD_PARTY_NOTICES.md).
