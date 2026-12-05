Expose host GPU devices to sandboxed tasks with the `dev` path mode

Set a character device, block device, or directory to `dev` under `sandbox.paths` to enable device access. For example, set `/dev/dri/renderD128` to `dev` to expose a GPU render node. Host permissions still govern access, and read-only tasks retain access to these devices.
