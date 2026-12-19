# AzerothCore Manager

A single Bash script to install and run an **AzerothCore WotLK** server
with **Playerbots** on Docker: one menu (or one command) for the server,
modules, backups, accounts and more.

## Requirements

- Debian, Fedora or Arch

## Installation

```bash
git clone https://github.com/miqcasrag/azerothcore-manager.git
cd azerothcore-manager
chmod +x azerothcore-manager.sh
./azerothcore-manager.sh
```

Then go to **Setup > Install**.

## Usage

```bash
./azerothcore-manager.sh              # main menu
./azerothcore-manager.sh server       # start/stop, status, logs, backups, configure
./azerothcore-manager.sh modules      # optional modules
./azerothcore-manager.sh sleep        # AutoSleep
./azerothcore-manager.sh backup       # AutoBackup
./azerothcore-manager.sh account      # accounts and GM levels
./azerothcore-manager.sh network      # realmlist address
./azerothcore-manager.sh setup        # install, update, rebuild, uninstall
```

Run `./azerothcore-manager.sh <section> --help` for each section's commands.

## Features

### 1. Server
- Start, stop, restart, status (also shown on the main menu) and logs.
- Manual backup and restore.
- Configure the realm (name, type, MOTD), performance (CPU threads,
  visibility), creatures (health, damage, behaviour) and the XP rates.

### 2. Modules
Install, remove, update, enable/disable and configure optional modules
(Auction House bot, autobalance, individual progression, LLM bot chat
and more). The required rebuild runs automatically afterwards. Modules
are installed disabled. Playerbots settings are grouped (population,
activity, level reset, gear, chat), and the random bots can be
deleted and recreated. LLM bot chat runs Ollama in its own container
(`ac-ollama`), reachable only by the server.

### 3. AutoSleep
Pauses the server when nobody is playing and wakes it up within a few
seconds when someone connects. The world server wakes first and the
login waits a few seconds for it (10 by default, set in Configure), so
you go straight to your characters.

### 4. AutoBackup
Scheduled backups (default every 4 hours, last 30 kept) with optional
upload to the cloud through rclone (default folder `AzerothCore-Backups`).

### 5. Account
Create and list accounts, or search one by part of its name to change
its username, password or GM level, or delete it (only accounts without
characters).

### 6. Network
Change the realmlist public and local address, picking one of the
detected addresses (LAN, Tailscale, Internet) or typing your own.

### 7. Setup
- **Install** — a new install, or **restore from a backup** (from a file
  or from rclone).
- **Update** — first the script itself from this repository (the old
  copy is kept as `.bak`), then AzerothCore with Playerbots, each
  module and `ac-ollama`, showing their new changes and asking one by
  one (`l` lists every change, or Ollama's release notes), keeping
  your settings. Everything accepted is built once at the end
  (`ac-ollama` needs no build). The main menu checks for updates
  every time it opens (in the background) and shows what's new, also
  in Setup; without a connection the check is skipped.
- **Rebuild** — recompile the server.
- **Uninstall** — full removal, Docker images included; offers a final backup first.

## Backups

Each backup is two linked files in `backups/`:

- `azerothcore-players-<date>.sql` — player databases (auth, characters,
  playerbots)
- `azerothcore-config-<date>.tar.gz` — `.conf` files and the installed
  modules with their exact commits

A restore needs both. The configuration archive contains secrets
(database password, API keys): keep it private. AutoSleep and AutoBackup
settings are not included.

## Disclaimer

This script was written with the help of an AI assistant. Review it
before running it on your system and use it at your own risk.
