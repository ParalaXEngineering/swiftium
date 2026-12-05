# Clipper2 provenance

The files in `clipper2/`, `clipper.engine.cpp` and `clipper.offset.cpp` are Clipper2 2.0.1 by Angus Johnson,
Boost Software License 1.0, from the official release archive:
https://github.com/AngusJohnson/Clipper2 (tag `Clipper2_2.0.1`, commit
`21ebba05db8894f0c7217ad35ea518080f324946`).

Archive: https://github.com/AngusJohnson/Clipper2/archive/refs/tags/Clipper2_2.0.1.tar.gz,
downloaded with curl on 2026-10-15, SHA-256
`2a3693aceab4aed3e39b743e038d87701acc53cf05ed7b2013aab3e0aec5287e`.
`LICENSE` is the archive's top-level licence file. Files kept, unmodified (SHA-256):

- `CPP/Clipper2Lib/src/clipper.engine.cpp` `4c66d5cd0c69a1d1caee2434a0099a9366771dcf186a8d987ab1b2d294872e98`
- `CPP/Clipper2Lib/src/clipper.offset.cpp` `ebc01258953212d20fed090a4a740f94926c3c6706a092fec4c5e9cb5292305a`
  (added 2026-11-19 from the same archive, its SHA-256 checked again first)
- `CPP/Clipper2Lib/include/clipper2/`, kept as `clipper2/` because `clipper.engine.cpp` includes the umbrella `clipper.h`:
  - `clipper.core.h` `91e7c1b418f59db4a8f30355e75f60e5d26adfd66c37578bcfd79f76ae8036ab`
  - `clipper.engine.h` `c3e8b7cabc80f5ab2592dd4401a8c445bd43422139ff216591aae94de1b5a175`
  - `clipper.h` `763c56acf64085af2b5081ca80466210507df3f49c53f9aaf3cce5597ed71e36`
  - `clipper.minkowski.h` `951b3f1d9b804f9fe9f1a142e6133c2efda2ba1c26c47e4c7de14c6d03a0eb39`
  - `clipper.offset.h` `00d0b670f40d030fad5cd658b71a34b8ff3185673825bbcc9f40e63d9216cbb2`
  - `clipper.rectclip.h` `279c6ae467cf9cec001c473d569dd7943a241690f5d64a17561efcb1a8e2e38e`
  - `clipper.triangulation.h` `a82d32e65583cce5a6d704796c54de3ddd2963d219057263a0f87f8d14a07d6c`
  - `clipper.version.h` `0d636f1599b09743496d5c15c7dcb5bc3101bd423d6745bf17e480edbffccdac`

The rectangle-clip and triangulation sources, the DLL export header, tests, demos
and the other language ports are not vendored (their headers declare unused code only). `bridge.cpp` and its C header are Swiftium glue, not
upstream code: `swiftium_clipper_boolean` (integer intersection, union, difference and xor with even-odd or non-zero
fill, the PolyTree result flattened as outer, holes, then nested islands) and `swiftium_clipper_offset` (closed polygons
or open paths with round or butt ends, round joins, Clipper2's arc tolerance).
Owner approved this dependency on 2026-10-15 and the offset source on 2026-11-19.
