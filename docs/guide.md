# Getting the OBS virtual camera back in the new Discord client on Linux

*18 December 2026*

When I stream to friends on Discord I don't share my screen. I share OBS. My scenes, overlays and capture card all go into OBS, OBS turns the result into a virtual camera, and I pick that camera in Discord's Devices tab. It's been reliable for months.

Then I switched to Discord's new desktop client, the one called Phoenix. It's a native app rather than the old Electron wrapper, and it's noticeably quicker, so I wasn't keen to go back. The catch was that OBS Virtual Camera had vanished from the Devices tab. My webcam and capture card were still there. The one thing I actually stream with wasn't.

This write-up is for anyone on Linux whose OBS virtual camera shows up in some apps but not in the new Discord client (or in anything else that gets its camera list from PipeWire). I've explained what's going on because it's a slightly odd one, but if you just want it fixed, skip to "The fix". There's a script that does it for you.

My setup: CachyOS with KDE Plasma on Wayland, PipeWire 1.6 with WirePlumber 0.5, OBS Studio 33 from the normal repos (not the Flatpak), Discord Phoenix 2.0, a USB webcam and an Elgato capture card.

## How my virtual camera was set up

A bit of background first, because the way I'd set things up turned out to matter.

OBS's virtual camera on Linux relies on a kernel module called **v4l2loopback**. It creates a fake webcam device (something like `/dev/video0`) that OBS writes video into and other apps read from as if it were a real camera. By default OBS loads that module the first time you start the virtual camera, which needs root, so you get a password prompt.

I got rid of the prompt a few weeks ago by loading the module at boot instead, with exactly the options OBS would have used:

```
echo v4l2loopback | sudo tee /etc/modules-load.d/v4l2loopback.conf
echo 'options v4l2loopback exclusive_caps=1 card_label="OBS Virtual Camera"' | sudo tee /etc/modprobe.d/v4l2loopback.conf
sudo modprobe v4l2loopback
```

On CachyOS the module comes with the kernel. On plain Arch it's in the `v4l2loopback-dkms` package.

I also made a virtual audio input called "OBS Virtual Camera Audio" that carries my stream mix. Discord picks the audio for a Devices tab source by finding the audio input with the most similar name, so naming it after the camera makes Discord choose the right audio by itself. It's a small PipeWire config file, `~/.config/pipewire/pipewire.conf.d/obs-virtual-camera-audio.conf`:

```
context.modules = [
    {   name = libpipewire-module-loopback
        args = {
            node.description = "OBS Virtual Camera Audio"
            audio.position = [ FL FR ]
            capture.props = {
                node.name = "capture.obs_vcam_audio"
                target.object = "YOUR_SOURCE_NAME"
                node.passive = true
                stream.dont-remix = true
                node.dont-fallback = true
                node.linger = true
            }
            playback.props = {
                node.name = "obs_vcam_audio"
                media.class = "Audio/Source"
                priority.session = 100
            }
        }
    }
]
```

`YOUR_SOURCE_NAME` is the internal name of the audio you want on the stream, which you can find with `pactl list sources short`. Neither of these is needed for the fix below. They're just how my machine was when it broke, and the first one is part of why it broke.

## The virtual camera missing from Discord Phoenix

### The problem

With OBS running and the virtual camera started, I opened Discord, went to share my screen and clicked the Devices tab. I got two entries:

```
OBSBOT Tiny 2 Lite (V4L2)
Elgato 4K60 Pro MK.2 (V4L2)
```

The webcam and the capture card, and no OBS Virtual Camera. The old client had always shown all three.

### Why it happens

The first thing I checked was whether the virtual camera existed at all:

```
cat /sys/devices/virtual/video4linux/*/name
```

That printed "OBS Virtual Camera", and `v4l2-ctl --list-devices` (from the `v4l-utils` package) showed it as `/dev/video0` with OBS feeding it video. So the kernel side was fine.

The clue was in Discord's list itself. "OBSBOT Tiny 2 Lite (V4L2)" with "(V4L2)" on the end is exactly how PipeWire names cameras. The old Electron client opened `/dev/video*` devices directly, like a browser does. Phoenix, as far as I can tell, asks PipeWire for the list of cameras instead. Discord doesn't document this, so that's my reading of the evidence, but it fits everything else and the fix confirmed it.

So the question became what PipeWire thought of the virtual camera:

```
wpctl status
```

In the Video section, "OBS Virtual Camera" was listed under Devices, but under Sources there were only the webcam and the capture card. PipeWire knew the device existed but hadn't made a camera out of it.

This shows what PipeWire recorded about each video device when it first looked at it:

```
pw-dump | jq -r '.[] | select(.type == "PipeWire:Interface:Device" and .info.props["api.v4l2.path"] != null) | [.info.props["api.v4l2.path"], .info.props["device.description"], .info.props["api.v4l2.cap.device-caps"], .info.props["device.capabilities"]] | @tsv'
```

The capture card came back as `:capture:`. The virtual camera came back as `:video_output:`.

That's the whole problem, and it comes down to the `exclusive_caps=1` option. OBS uses it because Chrome and other Chromium-based apps ignore any video device that claims to be both a camera and an output. With it set, the loopback device only says "I'm a camera" while something is writing video into it. The rest of the time it says "I'm an output".

WirePlumber, the part of PipeWire that decides which devices become cameras, looks at each video device once, when the device appears. Mine appears at boot, because I load the module at boot, and at that point OBS isn't running. So WirePlumber saw an output, didn't make a camera, and never looked again. Nothing tells it the device changed when OBS starts feeding it later.

Apps that open the device themselves ask it fresh each time and see a camera. Apps that ask PipeWire get the answer from boot. That's why the old Discord was fine and Phoenix isn't.

I haven't tested the stock setup where OBS loads the module on demand, but I'd expect the same result. The device appears a moment before OBS starts writing to it, and that moment is when WirePlumber takes its look.

You have this problem if, with the virtual camera running, `wpctl status` lists "OBS Virtual Camera" under Video > Devices but not under Video > Sources.

### The options

**Turn off exclusive_caps.** The device would then always claim to be a camera and WirePlumber would make the camera itself. But it would also always claim to be an output, and that's precisely what makes browsers and other Chromium-based apps ignore it. I'd be swapping one broken app for several.

**Restart WirePlumber after starting the virtual camera.** It looks again, sees a camera, done. It also cuts all audio for a second, including any call you're in, and you'd have to do it every time. No.

**Prod WirePlumber with a fake device event** (`udevadm trigger`). That needs root every time, which is the sort of thing I'd just got rid of.

**A PipeWire config file that creates the camera at a fixed path.** I actually wrote this one before noticing the flaw. The virtual camera was `/dev/video3` when I set it up last month and it's `/dev/video0` today. The number depends on what order devices turn up at boot, and the loopback device doesn't get one of the stable `/dev/v4l/by-id` links that real cameras do. A file that says `/dev/video0` would point at my webcam on some boots. You could pin the number with another module option or a udev rule, but that's more root-owned files for something that doesn't need them.

**A WirePlumber script.** WirePlumber can be extended with Lua scripts, and that would arguably be the tidiest home for this. But it ties the fix to WirePlumber's internal scripting interface, needs a WirePlumber restart to load, and is harder for other people to install and debug.

**Create the missing camera myself.** PipeWire will happily make a camera node for any video device if you ask it to, with `pw-cli`. That needs no root, doesn't restart anything, and can be undone instantly. A small background service can find the device by name rather than number, so renumbering doesn't matter. This is what I went with.

### The fix

#### 1. Try it by hand first (optional)

This creates the camera until you next log out, so you can check it solves your problem before installing anything. First find your virtual camera's device path:

```
v4l2-ctl --list-devices
```

Look for "OBS Virtual Camera" and note the `/dev/videoN` under it. Then, replacing `/dev/videoN` with yours:

```
pw-cli create-node spa-node-factory '{ factory.name = api.v4l2.source api.v4l2.path = "/dev/videoN" node.name = "v4l2_input.obs_virtual_camera" node.description = "OBS Virtual Camera" node.nick = "OBS Virtual Camera" media.class = "Video/Source" media.role = "Camera" object.linger = true }'
```

One warning about `pw-cli`: it reports success even when it fails, so read what it prints rather than trusting it went quietly. Run `wpctl status` again and OBS Virtual Camera should now be under Video > Sources. Close Discord's share dialog, open it again and check the Devices tab.

If you have GStreamer and its PipeWire plugin installed, you can also check frames are actually coming through, with the virtual camera started in OBS:

```
gst-launch-1.0 pipewiresrc target-object=v4l2_input.obs_virtual_camera num-buffers=10 ! video/x-raw,format=YUY2 ! videoconvert ! fakesink
```

It should start, take ten frames and stop without errors.

If you want to remove the hand-made camera before logging out, find its number in `wpctl status` and run `pw-cli destroy` with that number. Logging out removes it anyway.

#### 2. Make it permanent with the script

I've put the permanent version on GitHub as a small bash script that installs itself as a systemd user service:

https://github.com/jameskingtech/discord-obs-virtual-camera-fix

It needs PipeWire with WirePlumber, systemd, `jq` and `git`. On CachyOS or Arch:

```
sudo pacman -S --needed pipewire wireplumber jq git
```

Then, as your normal user (not with sudo, the script refuses to run as root):

```
git clone https://github.com/jameskingtech/discord-obs-virtual-camera-fix.git
cd discord-obs-virtual-camera-fix
less v4l2loopback-pipewire-nodes
./v4l2loopback-pipewire-nodes install
```

The `less` line is there because you should read a script before running it. It's about 300 lines and mostly plain.

If you did step 1, log out and back in first, or remove the hand-made camera, so you don't end up with two of them.

What `install` does is copy the script to `~/.local/bin`, write a service file to `~/.config/systemd/user`, and enable and start it. Nothing outside your home folder is touched.

What the service does:

- It finds every v4l2loopback device by looking for a file in `/sys` that only v4l2loopback devices have, and reads each one's name. So it doesn't care what number the device has, or what you've called it.
- For each one, it checks what WirePlumber recorded. If WirePlumber already saw a camera, it leaves that device alone, so you never get two entries. Otherwise it creates the camera node, exactly like the `pw-cli` command above, plus a tag so it can tell its own cameras apart from everything else.
- It keeps an eye on video devices being added or removed (with `udevadm monitor`), so it also copes with OBS loading the module part way through a session and with the device being renumbered.
- It restarts along with PipeWire, so the camera comes back after an audio restart.
- It only ever removes cameras carrying its own tag.

#### 3. Check it worked

```
~/.local/bin/v4l2loopback-pipewire-nodes status
```

On my machine that prints:

```
Service: active, enabled
/dev/video0 (OBS Virtual Camera): camera node provided by this script
```

Your device number may differ. If something looks wrong, the service log is here:

```
journalctl --user -u v4l2loopback-pipewire-nodes
```

Then reopen Discord's share dialog, go to Devices, and OBS Virtual Camera should be there with your OBS output in it.

#### 4. Undo it

```
~/.local/bin/v4l2loopback-pipewire-nodes uninstall
```

That stops and removes the service, removes the camera it created and deletes the installed script. Discord goes back to not seeing the virtual camera.

### Side effects and what I haven't tested

The service is one small bash process plus `udevadm monitor` running in the background, around 10 MB between them.

OBS Virtual Camera now shows up in camera lists for as long as the loopback device exists. With the module loaded at boot that's all the time, including when OBS is closed. It only has a picture while OBS's virtual camera is running. I haven't checked what Discord shows if you pick it while OBS isn't feeding it.

What I've confirmed: on my machine Discord Phoenix lists OBS Virtual Camera and shows the OBS output, and the script survives being restarted without doubling up the camera. It has a set of automated tests that run it against a fake device tree and a fake PipeWire, so the logic for renumbering, hotplugging and cleaning up is checked without needing real hardware.

What I haven't confirmed yet:

- A fresh login with OBS closed, then starting the virtual camera. I installed the fix while the virtual camera was already running. PipeWire did accept a camera on a device that wasn't reporting itself as one at the time (I tried it on another device), so I expect it to work, but I haven't run that exact sequence.
- The stock OBS setup where the module is loaded on demand. The script handles it and the tests cover it, but only with simulated device events.
- Whether Phoenix still picks "OBS Virtual Camera Audio" automatically, the trick from the setup section. I didn't check.
- Anything other than CachyOS. Nothing in the script is CachyOS specific, so any distribution with PipeWire, WirePlumber and systemd should behave the same, but I've only run it here.

If you try any of those, an issue on the repo saying how it went would be very welcome.

This also depends on how other people's software behaves today. If a future WirePlumber starts noticing when a loopback device turns into a camera, the script sees that WirePlumber has made the camera and stands aside, so nothing breaks and it simply stops being needed. If Discord changes how Phoenix finds cameras, the fix may stop making a difference, and uninstalling it is one command.

## The lesson

The quickest clue was a suffix. "(V4L2)" on the end of every camera name told me Discord wasn't looking at the devices any more, it was asking PipeWire, and from there `wpctl status` showed the gap in a few seconds. When a device shows up in one app but not another, it's worth working out who each app is actually asking.
