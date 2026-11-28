# Clip recorder storage

The daemon creates `recordings/` under the fixed fixtures directory and a hidden `.clip-staging/` directory inside it. Both are created with mode 0700 and must be owned by the daemon's user. The recorder refuses existing directories with a different owner or mode. It creates WAV files with mode 0600, stages them privately and publishes them without overwriting an existing name. On startup it removes its own interrupted staging files.

Other processes running as the owner are trusted; the recorder protects against other users and remote peers.
