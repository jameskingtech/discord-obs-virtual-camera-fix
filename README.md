# OBS Virtual Camera missing in Discord on Linux (PipeWire fix)

A small script that makes the OBS Virtual Camera show up again in apps that list
cameras through PipeWire, such as the new Discord desktop client ("Phoenix").

It runs as a systemd user service. It needs no root, changes no system files and
can be removed with one command. The only places it writes to are `~/.local/bin`
and `~/.config/systemd/user`.

The full story, with the diagnosis, the options that were ruled out and a way
to try the fix by hand first, is in [docs/guide.md](docs/guide.md).

## The problem

You start the virtual camera in OBS. Your webcam and capture card appear in
Discord's device list (Share Your Screen, Devices tab), but "OBS Virtual Camera"
does not. It worked in the old Discord client, and it still works in apps that
talk to V4L2 directly.

You have this problem if, with the OBS virtual camera running:

```
cat /sys/devices/virtual/video4linux/*/name    # prints "OBS Virtual Camera"
wpctl status                                   # lists it under Video > Devices, but NOT under Video > Sources
```

## Why it happens

OBS creates its virtual camera with the `v4l2loopback` kernel module, using the
option `exclusive_caps=1`. With that option the device only reports itself as a
camera while OBS is feeding it. The rest of the time it reports itself as a video
output.

WirePlumber (PipeWire's session manager) looks at each video device once, at the
moment the device appears. If OBS is not feeding the device at that moment,
WirePlumber records it as output-only and never creates a camera for it. It does
not look again when OBS starts the virtual camera, because nothing tells it that
the device has changed.

Apps that open `/dev/video*` themselves never noticed. Apps that ask PipeWire for
the list of cameras do not see the virtual camera at all.

## The fix

```
git clone https://github.com/jameskingtech/discord-obs-virtual-camera-fix.git
cd discord-obs-virtual-camera-fix
less v4l2loopback-pipewire-nodes        # read it before you run it
./v4l2loopback-pipewire-nodes install
```

Then reopen the camera list in the app. If the app still does not show the
camera, restart the app.

What `install` does:

- copies the script to `~/.local/bin/v4l2loopback-pipewire-nodes`
- writes `~/.config/systemd/user/v4l2loopback-pipewire-nodes.service`
- enables and starts that user service

The service creates a PipeWire camera for every v4l2loopback device that
WirePlumber left without one. It keeps watching for video devices being added or
removed, so it also works when OBS loads the module on demand in the middle of a
session, and when the device number changes between boots.

### Requirements

PipeWire with WirePlumber, systemd, `bash` and `jq`. On CachyOS and Arch:

```
sudo pacman -S --needed pipewire wireplumber jq
```

On other distributions `pw-cli` and `pw-dump` can live in a separate package
(`pipewire-bin` on Debian and Ubuntu, `pipewire-utils` on Fedora).

### Check it

```
~/.local/bin/v4l2loopback-pipewire-nodes status
```

If `~/.local/bin` is on your `PATH` you can leave the directory off.

Example output:

```
Service: active, enabled
/dev/video0 (OBS Virtual Camera): camera node provided by this script
```

Logs:

```
journalctl --user -u v4l2loopback-pipewire-nodes
```

### Remove it

```
~/.local/bin/v4l2loopback-pipewire-nodes uninstall
```

This stops and removes the service, removes the cameras it created and deletes
the installed script.

## Things to know

- The camera stays in the list for as long as the v4l2loopback device exists,
  including while OBS is closed. It only delivers video while the OBS virtual
  camera is started.
- If WirePlumber did see the device as a camera (it probed it while OBS was
  already feeding it), the script leaves that device alone, so you never get two
  entries for one camera. It goes by what WirePlumber recorded about the device.
  If you have your own WirePlumber rule that disables the device, the script
  will not step in.
- The script only ever removes cameras it created itself. It marks them with the
  property `v4l2loopback-pipewire-nodes.managed`.
- It works for any v4l2loopback device, not only the one OBS creates. The camera
  is named after the device's card label.

## What has been tested

Tested on CachyOS (kernel 7.3.9) with PipeWire 1.6.12, WirePlumber 0.5.21,
OBS Studio 33.0.3, v4l2loopback 0.15.4 and Discord Phoenix 2.0, with
v4l2loopback loaded at boot. The virtual camera appears in Discord and streams.
Camera labels containing punctuation and non-ASCII characters were checked
against the real `pw-cli`.

Not yet tested on real hardware:

- Logging in with OBS closed and starting the virtual camera afterwards. The
  fix was installed while the virtual camera was already running. PipeWire does
  accept the camera being created on a device that is not reporting video
  capture at that moment (checked on another device), so this is expected to
  work, but the full sequence has not been run yet.
- OBS loading the module on demand (the default if you have not set
  v4l2loopback to load at boot). The script handles that case and the logic is
  covered by the automated tests, but it has only been run against simulated
  device events.
- Distributions other than CachyOS. Nothing in the script is specific to CachyOS,
  so it should behave the same on any distribution with PipeWire, WirePlumber and
  systemd.

If you try either of these, please open an issue and say how it went.

## How it works

For each v4l2loopback device (found through
`/sys/devices/virtual/video4linux`, by the `max_openers` attribute that only
v4l2loopback has) the script asks PipeWire what WirePlumber recorded when it
probed the device:

- WirePlumber saw a camera (the `V4L2_CAP_VIDEO_CAPTURE` bit is set). Nothing to
  do.
- WirePlumber saw an output-only device, or has no record of it. The script
  creates a camera node with
  `pw-cli create-node spa-node-factory { factory.name = api.v4l2.source ... }`,
  the same kind of node WirePlumber would have created.

The service runs that check at start, and again each time `udevadm monitor`
reports a video device being added or removed. It restarts together with
PipeWire and WirePlumber, so the camera comes back after an audio restart.

## Development

```
tests/run-tests.sh
shellcheck v4l2loopback-pipewire-nodes tests/run-tests.sh
```

The tests run the real script against a fake sysfs tree and a small fake of
PipeWire, so they need neither PipeWire nor a v4l2loopback device. They point
the script at the fake tree with the `V4L2LOOPBACK_SYSFS_DIR` environment
variable. Set `SCRIPT_UNDER_TEST` to run them against a different copy of the
script.
