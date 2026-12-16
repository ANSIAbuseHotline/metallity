# Metallity

Metallity (formerly Termhost) is a native macOS compositor for live
terminal visuals. Run terminal applets in independent panes, adjust
their live parameters, and send the result to OBS over Syphon.

## Pane editing

Click **Panes** in the running preview window. Drag a divider to resize,
or drag one tile onto another to swap them. Use **+ Right** or
**+ Below** to split the selected tile. Click **Done** to exit.

## Build

On macOS with the Xcode Command Line Tools installed:

    make -f Makefile.syphon termhost msgeq7

This builds the host and the standalone Core Audio spectrum meter.
For Syphon output, run the host from a macOS app bundle containing a
Metal-capable Syphon.framework. The command above builds executables,
not the app bundle. Optional visual applets are not included here.

## License

Metallity's own code is licensed under the GNU General Public License,
version 3 only. See [LICENSE](LICENSE). Third-party components retain
their own licenses.
