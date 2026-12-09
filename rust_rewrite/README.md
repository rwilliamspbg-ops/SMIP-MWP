# Rust rewrite workspace

This folder contains a scaffolded Rust workspace for translating SMIP-MWP to Rust.

Members:

- wire
- crypto
- routing
- datapath
- afxdp
- cli
- bench

## Status

Experimental scaffold. Some crates are translated, but the workspace is not
production-complete and is not part of the current Go runtime path. See
`INVENTORY_AND_TRANSLATION_MAP.md` for translation status.

Next steps: inventory Go packages and create translation map; implement crates.
