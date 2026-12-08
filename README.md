# docker-compose-updater

Updates every Docker Compose project on a host that has running containers, in one run, from a systemd timer.

Projects come from `docker compose ls`. A stopped stack is never started, and a newly running stack is picked up without any config change.

## What a run does

For each project, in order:

1. `git pull --ff-only`, when the project's directory is the top of a git checkout with an upstream branch. It stops if tracked files have uncommitted changes. A directory that isn't a checkout is not pulled.
2. `docker compose pull` for every image in the compose file.
3. `docker compose build --pull` for every service with a `build` section. It runs on every run, so base-image and dependency updates arrive even when the source is quiet. When nothing changed, the build is cached and Compose leaves the container alone.
4. `docker compose up -d`, which recreates only containers whose image or config changed.
5. Removes the images this run replaced: an image a container of the project used before the run that is untagged now. Other images on the host are not touched. The run never runs `docker image prune`.

A project that fails is logged, and the run goes on to the others. The run exits 1 if any project failed, and the next scheduled run tries again. Only one run goes at a time: a second run exits while the first holds `.update.lock`, which sits beside the script.

## Requirements

- Linux with systemd
- Docker Engine with the `docker compose` v2 plugin
- `jq`

## Install

```bash
sudo ./install.sh                  # asks first; the timer runs daily at 04:17
sudo ./install.sh --yes            # no prompt
sudo ./install.sh --on-calendar '*-*-* 03:30:00'
```

The service runs as the user who owns this directory, so that user needs access to Docker. `install.sh` warns if that user is not in the `docker` group.

```bash
systemctl list-timers docker-compose-updater.timer      # next run
sudo systemctl start docker-compose-updater.service     # run now
journalctl -u docker-compose-updater.service            # logs
```

To see what a run would do, changing nothing:

```bash
./update-compose-projects.sh --dry-run
```

## Uninstall

```bash
sudo ./uninstall.sh            # asks first
sudo ./uninstall.sh --yes      # no prompt
```

This stops and disables the timer, then removes its service and timer files. Project directories, their containers and images, and `.no-auto-update` files are left alone. Running `uninstall.sh` again does nothing once the units are gone.

## Pausing

Create `.no-auto-update` in a project's directory. The run skips that whole project, including `up -d`, so services you stopped on purpose stay stopped. Remove the file to resume. Other projects keep updating.

## Things to know

- Run only one updater timer per host. Two timers would update the same projects under different lock files.

- Pulling a new image recreates the containers that use it, and their dependents. For a VPN gateway with containers that share its network, that drops their connections for a moment. Pause that project if that matters at 04:17.
- `up -d` also starts a stopped service in a project that has other services running. Pause the whole project to keep a deliberately stopped stack down.
- A checkout's `git pull` runs on every run. A checkout that tracks a remote gets whatever is on that remote's branch.
- The project directory and the `PATH` that `install.sh` runs with can't contain spaces, `%`, `$`, quotes, or backslashes. The systemd unit files would need escaping that the script doesn't do, so `install.sh` refuses them. If you move Docker or `jq` to another directory, run `sudo ./install.sh --yes` again to pick up the new `PATH`.

## Tests

```bash
tests/test-update.sh        # no root, no network; stubs docker, uses a local git remote
sudo tests/test-install.sh  # root; runs the real systemd-analyze, stubs docker and systemctl
```

`test-install.sh` needs a `nobody` account. It points `UNIT_DIR` at a scratch directory, so `/etc/systemd` is not touched.
