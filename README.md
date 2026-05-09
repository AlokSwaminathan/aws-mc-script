# AWS Minecraft World-On-NVMe Registration

This repo contains a registration script for running Minecraft server files from
gp3 while putting only the `world/` directory on fast EC2 instance-store NVMe.

This assumes your backup mod writes world backups into a folder under the server
directory. On startup, the generated service symlinks `<server>/world` to the
NVMe-backed world directory, restores the newest backup only when the NVMe world
is missing, and then starts Minecraft.

## Layout

Put each server pack wherever you want on persistent storage:

```text
<server-path>/
  run.sh
  <backup-folder>/   # backups made by the mod/server
```

The live world is restored into:

```text
/mnt/minecraft_live/<server-id>/world/
```

The persistent server path becomes:

```text
<server-path>/world -> /mnt/minecraft_live/<server-id>/world
```

## Register A Pack

```bash
sudo ./register_mc.sh <server-path> <backup-folder>
sudo systemctl start mc-startup.service
```

Example:

```bash
sudo ./register_mc.sh /home/ec2-user/persistent_servers/atm9 simplebackups
```

Relative paths are resolved from the directory where you run the script:

```bash
cd /home/ec2-user/persistent_servers
sudo /path/to/register_mc.sh atm9 simplebackups
```

## Generated Service

`mc-startup.service` does all runtime setup:

- Detects and mounts the AWS instance-store NVMe device.
- Creates `/mnt/minecraft_live/<id>/world`.
- Preserves any existing real `<server>/world` directory by moving it aside once.
- Symlinks `<server>/world` to the NVMe world directory.
- Restores the newest backup from `<server>/<backup-folder>` only when
  `/mnt/minecraft_live/<id>/world/level.dat` is missing. If no backup exists,
  it starts with an empty NVMe world and lets Minecraft create the world.
- Starts the server in a `tmux` session named `mc_console`.
- Restarts the server process if it exits. Crash restarts keep the current NVMe
  world instead of restoring an older backup.

Supported restore archive formats are `.zip`, `.tar.gz`, and `.tgz`.

If the newest archive contains a top-level `world/` folder, that folder's
contents are restored. Otherwise, the archive contents are treated as the world
directory contents directly.

## Important Assumptions

- The gp3 volume must already be mounted at `/home/ec2-user` or wherever
  your server path points.
- The backup mod should create complete world backups under `<backup-folder>`,
  relative to the server directory.
- Files outside `world/` remain on gp3 and are not restored from the world
  backup.
- The script auto-detects AWS instance-store NVMe via
  `/dev/disk/by-id/nvme-Amazon_EC2_NVMe_Instance_Storage_*`. If your instance
  exposes storage differently, pass `NVME_DEVICE=/dev/...`.
- The AMI needs `tmux`, `tar`, `unzip`, `findmnt`, and standard GNU coreutils.
- `run.sh` should run in the foreground. Do not make `run.sh` fork itself into
  the background, or systemd will not supervise it correctly.

## Useful Overrides

```bash
sudo env MC_USER=ec2-user \
  LIVE_ROOT=/mnt/minecraft_live \
  ./register_mc.sh <server-path> <backup-folder>
```

## Operations

Attach to the console:

```bash
sudo -u ec2-user tmux attach -t mc_console
```

Follow startup logs:

```bash
sudo journalctl -u mc-startup.service -f
```
