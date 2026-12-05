# Earcut provenance

`earcut.hpp` is Mapbox earcut.hpp v2.2.4, ISC licensed, from the official source:
https://raw.githubusercontent.com/mapbox/earcut.hpp/v2.2.4/include/mapbox/earcut.hpp

The accompanying LICENSE is from the same tag. Downloaded through the web
retrieval tool on 2026-10-13; line content preserved, web presentation whitespace
normalized. SHA-256 of the vendored header:
`44b757ec9bb3b1bc9f56f7cdb02d458b0d347a3271fa9f0a2dffc0e904dc3b67`.

`bridge.cpp` and its C header are Swiftium glue, not upstream code. This is the
approved earcut implementation, with no other external geometry dependency.
Swift validates ring topology and mesh area before a mesh enters the scene.
