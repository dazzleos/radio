# Radio

Internet radio for [Dazzle](https://github.com/dazzleos/dazzle): thousands
of stations from around the world, the most listened to near you or
everywhere, or found by name.

Install it on Dazzle from Settings, Software.

## Where the stations come from

[radio-browser.info](https://www.radio-browser.info), a free directory of
internet radio stations that anyone can add to, with an open API
(https://api.radio-browser.info). Radio asks it for stations (sending only
what it searches for, and "DazzleRadio" as its name), and tells it when a
station is played, as it asks clients to, so that what is popular stays
up to date. A station missing or wrong can be added or fixed on its site.

Stations are played straight from their own servers. Radio plays MP3 and
AAC (AAC-LC; HE-AAC, "AAC+", plays without its upper frequencies) streams,
which are nearly all of them; HLS and Ogg streams are not listed.

## Building

Radio is built with Dazzle's modules and tools, through Dazzle's `addApp`
(see its `build.zig`): a commit of Dazzle's, as `build.zig.zon` pins it.
Zig is the version Dazzle's `scripts/zig` fetches:

    git clone https://github.com/dazzleos/dazzle ../dazzle
    ../dazzle/scripts/zig build test    # the tests, on this computer
    ../dazzle/scripts/zig build         # the program, and zig-out/apps

With changes of your own to Dazzle, build with that checkout instead:
`--fork=../dazzle`.

The decoders are Dazzle's (`audio.mp3`, `audio.aac`). To try it on Linux,
where there is no sound manager, what is played can be written to a file
(raw 16 bit stereo, at the station's rate):

    RADIO_PCM=/tmp/radio.raw zig build run -Dplatform=linux
