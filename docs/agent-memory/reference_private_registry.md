---
name: private-registry-nickv
description: private container registry at registry.apps.nickv.me hosts forked/patched images for this cluster
metadata: 
  node_type: memory
  type: reference
  originSessionId: f172211b-5ef8-4420-bf69-3fb2d3bb7b61
---

`registry.apps.nickv.me` is the user's private container registry, hosted on the Flatcar VM `vmflatregistry01` (`172.16.1.128`). It mirrors upstream images and hosts self-built/forked ones (e.g. the jellyfin fork, `nijave/cukk`, `nijave/yt-dlp`) rather than proxying Docker Hub on pull. When you see this hostname in a manifest's `image:` field, check `renovate.json` and the build source to tell whether it is a local fork or a mirror of an upstream image.
