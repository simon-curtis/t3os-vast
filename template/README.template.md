# t3os agent box

Claude Code, Codex and [T3 Code](https://t3.codes) with the tools and agent screens of [t3os](https://github.com/pingdotgg/t3os), on Ubuntu 26.04. Unofficial.

1. Add your SSH key to vast.ai **before** you rent.
2. Connect as `user`, not as `root`, and keep the tunnel open:
   `ssh -p <port> user@<ip> -L 3773:localhost:3773 -L 5999:localhost:5999`
3. Sign in: run `claude`, or `codex login --device-auth`.
4. Run `t3 pair`, and open http://localhost:3773 on your computer.
5. To watch the screen, open a VNC viewer on `localhost:5999`. `t3os-connect` prints the password.

Only SSH is public. Optional: set `TAILSCALE_AUTHKEY` in your vast.ai account to join your tailnet.

**Destroying the instance deletes everything on it. Push your work to Git.**
