# vpn-pause

A tiny, free kill switch for macOS: when your VPN drops, the apps you choose are **paused** (frozen, not closed). When the VPN comes back, they continue exactly where they left off. Everything else on your Mac keeps working.

Comes as a menu bar app (**VPN Pause.app**) and as a command-line script (`./vpn-pause`). No dependencies, no admin rights.

## Menu bar app

Build and install (needs Xcode Command Line Tools: `xcode-select --install`):

```bash
./build.sh install
```

This puts **VPN Pause.app** in /Applications and starts it. A shield appears in the menu bar. Click it to:

- **Add Application…**: pick any app to protect (Claude and Antigravity are added by default if installed)
- **Allow current IP**: with your VPN on, click this once (repeat for each VPN server you use)
- **Allow current country** / **Add country…**: allow any IP in a whole country (e.g. `DE` for Germany), so switching VPN servers inside that country never pauses anything. The country is looked up once per new IP via ipinfo.io (country.is as backup) and cached for an hour. Country databases are occasionally wrong about a VPN server's location.
- **Launch at login**: turn on and it starts automatically after every restart
- **If VPN stays down**: keep apps paused, or quit them after 30 s / 1 min / 5 min
- **Resume all apps now**: emergency un-pause (turns protection off until you turn it back on)

Menu bar icon: 🔒 shield = protected, ⏸ = apps paused, ⛔ = apps closed, plain shield = not set up or off.

Settings live in `~/Library/Application Support/vpn-pause/settings.json`. The app and the script have separate settings, so use one or the other.

## How it works

- Every 2 seconds it checks your public IP and compares it to the VPN IPs you allowed.
- If the network route changes (for example the VPN tunnel disappears), it pauses the apps right away, then checks the IP.
- Wrong IP or no internet: apps stay paused (`SIGSTOP`). A paused app runs no code and sends nothing; its window just stops responding.
- Right IP again: apps resume (`SIGCONT`).
- Optional: quit the apps if the VPN is not back after N seconds (`KILL_AFTER`).
- If vpn-pause itself is stopped, it resumes the apps first, so nothing is left frozen.

## Command-line script (alternative)

```bash
chmod +x vpn-pause
```

1. Turn your VPN **on**, then save its IP as allowed:

   ```bash
   ./vpn-pause learn
   ```

   This creates `config.sh`. If your VPN hands out different IPs in the same range, edit `ALLOWED` and use a prefix like `"203.0.113."`. Run `learn` again on each VPN server you use.

2. Edit `APPS` in `config.sh` (Claude.app and Antigravity.app are on by default).

3. Check it:

   ```bash
   ./vpn-pause check
   ```

4. Run it in the foreground to try it out (Ctrl+C to stop):

   ```bash
   ./vpn-pause run
   ```

5. Or install it to run in the background at every login:

   ```bash
   ./vpn-pause install
   ```

   Log: `~/Library/Logs/vpn-pause.log`. Remove with `./vpn-pause uninstall`. Keep the folder where it is after installing; the login item points to it.

## Commands

| Command | What it does |
|---|---|
| `run` | Watch and pause/resume (default) |
| `check` | Show current IP, whether it's allowed, and the matched app PIDs |
| `learn` | Add your current public IP to the allowed list |
| `resume` | Emergency: un-pause all configured apps now |
| `install` / `uninstall` | Start/stop the background login item |

## Limitations

- Checks IPv4 only. If your VPN leaves IPv6 outside the tunnel, apps could still leak over IPv6. Disable IPv6 on your network interface if that matters.
- VPN clients that work as a system proxy only (no tunnel) are not seen by the IP check, which goes direct.
- Between checks there's a window of up to `INTERVAL` + lookup time.
- macOS only. The app needs macOS 12 or newer.

## License

MIT
