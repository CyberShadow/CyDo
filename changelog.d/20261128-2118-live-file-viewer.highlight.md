Preview local files directly from task messages

Use **Expand** next to a local file link for an inline preview or **Open in file viewer** to inspect the file. The viewer supports HTML and SVG previews and source views.

For remote HTML and SVG previews, enable authentication and set `CYDO_CONTENT_HOST`. CyDo refuses to start if `CYDO_CONTENT_HOST` is set with `CYDO_AUTH=disabled`. Source view works without a content host.

Commits: e5f545ec e7498167 3704a39a c3cb9eb9 7c61bee2 7d591224
