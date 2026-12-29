# Zabbix Kiosk

Turns a minimal Ubuntu computer into a Zabbix wallboard. After boot it logs in to
Zabbix automatically and shows the selected dashboard in fullscreen kiosk mode.

## Features

- Installs only what is needed: `cage` (kiosk compositor), Google Chrome, Python and a few libraries
- Automatic login, including after a session expires or the server was unreachable
- Periodic dashboard reload, so changes made on another computer show up
- Adjustable display scale
- Mouse cursor hidden over the dashboard

## Requirements

- Ubuntu Server 24.04 or 26.04 LTS (amd64)
- Internet access during installation
- A Zabbix server and a user with access to the dashboard (tested by the author on Zabbix 8.0)

## Installation

```bash
sudo bash install-zabbix-kiosk.sh
sudo reboot
```

The installer asks for:

| Question | Default |
|---|---|
| Zabbix server address | (required); `http://` and `/zabbix` are added if missing |
| Username and password | (required) |
| Dashboard ID | `99` |
| Reload interval in minutes (`0` = disabled) | `5` |
| Display scale in percent (50-200) | `100` |

To change any setting, run the installer again and reboot.

## Zabbix setup

- Create a dedicated user for the kiosk.
- Share the dashboard with that user (**Read-only** is enough).
- Give the user's group **Read** permission on the host groups shown on the dashboard.

## Security

The password is stored **unencrypted** in `/etc/zabbix-kiosk/config.json`, readable
by root and the `kiosk` user. Use an account with minimal permissions, prefer
`https://`, and never commit that file to a repository.

## Troubleshooting

- Kiosk log: `journalctl -u zabbix-kiosk -f`
- Restart the kiosk: `sudo systemctl restart zabbix-kiosk`
- Text console: `Ctrl+Alt+F2`
- Dashboard does not fit the screen: set a lower display scale, e.g. `80`
