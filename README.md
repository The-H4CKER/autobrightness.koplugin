# Auto brightness

Inverse frontlight control for the Kindle Paperwhite 5 Signature Edition in
KOReader 2025.04 and later. The defaults use level 6 in darkness, fade through
intermediate levels, and turn the light off at 1.5 lux. A manual brightness
change silently disables automation until you activate it again.

## Install or update

1. Switch off Amazon Auto Brightness. Disable KOReader Automatic dimmer and
   the separate daytime frontlight switch in Auto warmth. Warmth adjustment
   itself can stay on.
2. Exit KOReader. Extract the complete archive into `/mnt/us/koreader/plugins/`.
   Overwrite the previous plugin files. Check that `main.lua` and both
   `autobrightness_*.lua` modules are directly inside `autobrightness.koplugin/`.
3. Restart KOReader. Enable the plugin in Plugin management if needed.
   Open **Settings > Screen > Auto brightness** and select **Activate**.
   Its default position is just before Auto warmth. A custom menu order can
   change the position.

**Updating preserves your settings.** Check the upper threshold if the
previous version saved 1.2 lux. Change it to 1.5 lux to use the new cutoff.
Existing advanced values also take precedence. The obsolete `lipc_fallback`
and `fast_confirm_seconds` keys are ignored.

## Controls

| Menu item | Default | Meaning |
| --- | --- | --- |
| Activate | Off | Enable automatic adjustment. |
| Lower threshold | 0.2 lux | Use maximum brightness at or below this reading. |
| Upper threshold | 1.5 lux | Target zero at or above this reading. |
| Maximum brightness | 6 | Highest automatic level, from 1 to 24. |

The thresholds apply to filtered readings after any glow correction.
Between them the default target drops linearly. At 0.85 lux the nominal
target is 3. Hysteresis lets a nearby level hold until a change is meaningful.
For example, at 1.288 lux the light can stay off or remain at level 1.
To turn off sooner, lower the upper threshold.

## Response and power

A separate LuaJIT process reads fractional lux from the IIO sensor, preferring
the OPT3001. KOReader controls the frontlight. The reader waits for a request
between measurements. No conversion runs on the UI thread. On the measured
PW5 SE each sensor read took about 0.87 seconds. With the two-second pause
and the first reply check at 0.9 seconds, normal samples are about 2.9 seconds
apart. Actual battery use has not been measured.

- **Wake.** Start measuring about 0.1 seconds after resume. Allow Kindle about
  1.2 seconds in total to restore brightness before acting on that first
  reading. From off in darkness, the first step is then level 1 and level 6
  follows about a second later. These are targets for a responsive device.
  A failed first read returns to ordinary filtering.
- **Ordinary reading.** With smoothing enabled, both of the last two readings
  must independently justify switching on. A possible switch-on triggers
  another measurement immediately. A three-sample median filters isolated
  shadows. Normal sampling pauses during a ramp.
- **Manual changes.** The plugin checks KOReader brightness events and the
  level reported by PowerD. Another intensity controller can also disable
  automation. Warmth-only events do not. Closing a book, suspending or
  disabling the plugin discards in-flight replies.
- **Errors.** Missing or invalid measurements leave the light alone and clear
  sample history. A reply collected three seconds or more after its request is
  discarded and a new measurement starts. After losing the sensor or worker,
  or if no reply arrives, retry after at least five seconds. If a brightness
  read or write fails, discard any ramp target and measure again. A failed
  read is not treated as a manual change.

If PowerD reports `flAuto = 1` on activation, before a step or after a failed
measurement, the plugin disables itself. This guard depends on the installed
PowerD exposing that property. The plugin never changes `flAuto`, the sensor
integration time or Amazon configuration files directly. Normal brightness
writes still pass through the Kindle service. Its cached integer `alsLux`
property is never used as a sensor fallback.

## Advanced settings

Settings live in `/mnt/us/koreader/settings/autobrightness.lua`. The plugin
flushes changes after 0.5 seconds or on suspend, close or settings flush.
Exit KOReader before editing this file. Omitted keys use the defaults.

| Key | Default | Meaning |
| --- | --- | --- |
| `curve_mode` | `"linear"` | Also accepts `"log"` for a steeper drop near darkness. |
| `hysteresis_lux` | 0.2 | Margin around intermediate steps, in lux. |
| `self_glow_per_level` | 0 | Additional lux to subtract per reported level. Leave at zero unless measured. |
| `poll_seconds` | 2 | Whole seconds between a completed reading or ramp and the next normal request, 1 to 30. |
| `median_window` | 3 | Odd window size from 1 to 9. A value of 1 disables smoothing and confirmation. |
| `fast_dark` | true | Two consecutive dark readings from off bypass a longer bright history. |
| `ramp_up_step` | 0.2 | Seconds per upward step. Zero requests an instant change. |
| `ramp_down_step` | 0.3 | Seconds per downward step. Zero requests an instant change. |

## Quick check

With the light off and automation active, suspend and wake in darkness.
Turn a page during the adjustment and swipe to another brightness. Your
chosen level should hold and **Activate** should be unchecked. Reactivate
in a lit room and allow several seconds for the fade to zero.

## Optional diagnostics

For a read-only sensor check over SSH, use the following commands while
KOReader is closed and Amazon Auto Brightness is off. The first command
should print 0. The last command tests discovery, worker startup, the socket
and two sensor conversions. It does not set brightness or save preferences.

```sh
lipc-get-prop com.lab126.powerd flAuto
cd /mnt/us/koreader || exit 1
./luajit plugins/autobrightness.koplugin/test_sensor.lua
```

Standalone tests from the plugin folder use LuaJIT and simulate KOReader.
They run the real worker loop on a temporary file.
The sensor diagnostic above requires the Kindle environment.

```sh
cd /mnt/us/koreader/plugins/autobrightness.koplugin || exit 1
/mnt/us/koreader/luajit test_curve.lua
/mnt/us/koreader/luajit test_runtime.lua
grep -i autobrightness /mnt/us/koreader/crash.log | tail -n 15
```