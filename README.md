# t3os for vast.ai

A vast.ai template with the agent environment of [t3os](https://github.com/pingdotgg/t3os):
Claude Code, Codex, T3 Code, about 25 command line tools, Chrome, Playwright, and a private
screen for each agent session. It is not an official t3os or vast.ai project.

t3os itself installs from a USB stick onto a whole PC, so it cannot run on vast.ai. This image
puts the parts that make sense in a container on top of vast.ai's Ubuntu 26.04 base image.

## Publish the image and create the template

vast.ai downloads the image from a registry, so it has to be in one first.

1. The workflow in `.github/workflows/image.yml` builds the image on each push to `main`, tests
   it, and pushes it to `ghcr.io/simon-curtis/t3os-vast`. A fork gets its own.
2. The package must be public, or set `REGISTRY_USER` and `REGISTRY_TOKEN` (a token with
   `read:packages`) in the next step.
3. Create the template. It is private to your account:

   ```sh
   VAST_API_KEY=... template/create.sh ghcr.io/simon-curtis/t3os-vast:<tag>
   ```

   `--print` shows the request and sends nothing. By hand, in the template editor: the image,
   launch mode SSH with a direct connection, `entrypoint.sh` as the on-start script, 64 GB of
   disk, no ports.

A template applies to new instances. It does not change one that runs already.

## Use it

Add your SSH key to vast.ai **before** you rent. Then connect as `user`, not as `root`:

```sh
ssh -p <port> user@<ip> -L 3773:localhost:3773 -L 5999:localhost:5999
claude                        # or: codex login --device-auth
t3 pair                       # then open http://localhost:3773 on your computer
```

`t3os-connect` prints this with the right address, and the password for a VNC viewer on
`localhost:5999`. Each agent screen has its own port, which `t3os-space list` shows.

| Variable | Effect |
|---|---|
| `TAILSCALE_AUTHKEY` | Joins your tailnet. Set it in your vast.ai account, not in the template. Use a one-time key with a tag, because agents on the box can read it. |
| `TAILSCALE_HOSTNAME` | Name on the tailnet. Default: `t3os-vast-<instance>` |
| `T3OS_UPDATE_AGENTS=0` | Stops the hourly update of Claude Code and Codex |
| `T3OS_GPU_SCREENS=off` | Screens render on the CPU, also where the GPU would work |

## What is different from a t3os PC

| t3os PC | Here |
|---|---|
| systemd user services | supervisor: `sudo supervisorctl status`. `systemd-run --user`, `systemctl --user` and `journalctl --user` are small replacements for the common cases, in `units.py`. No timers and no memory limits. |
| Browser sandbox works | Off, because the container blocks user namespaces. `google-chrome` adds `--no-sandbox` only when it has to. Do not let agents open pages that you do not trust. |
| Codex's own command sandbox | It needs user namespaces too. If it fails, choose Full access for Codex. |
| Firewall | No port is published but SSH. T3 Code and VNC listen on localhost. |
| Tailscale | Off without a key. In userspace mode: others reach the box, but programs on the box do not reach the tailnet. |
| Updates | A new image. Change `T3OS_COMMIT` and `BASE` in the `Dockerfile`. |
| Your disk | A stranger's disk. The host can read it, and it is deleted with the instance. |

Left out: kernel, drivers, disk setup, Wi-Fi, watchdogs, avahi, and t3os's anonymous install ping.

The image has no CUDA toolkit, because PyTorch and most wheels bring their own. If you need
`nvcc`, build with the `BASE` that the `Dockerfile` names. It adds about 5.5 GB to the download.

## Test

```sh
docker build -t t3os-vast:dev .
test/smoke.sh docker t3os-vast:dev
```

The test starts the image as vast.ai does, with Docker's default limits. It checks the services,
the tools, Chrome and the desktop tools, then stops and starts the container and checks again.

`LICENSE.t3os` is the MIT license of t3os. The image contains files from it.
