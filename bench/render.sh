#!/bin/sh
# One small Cycles render of Blender's default scene: a real, repeatable CPU-heavy job.
# Usage: bench/render.sh [samples]. The picture is thrown away.
OUT="${TMPDIR:-/tmp}/headroom-render-$$"
/Applications/Blender.app/Contents/MacOS/Blender -b --factory-startup -noaudio --python-expr "
import bpy
s = bpy.context.scene
s.render.engine = 'CYCLES'
s.cycles.device = 'CPU'
s.cycles.samples = ${1:-64}
s.render.resolution_x, s.render.resolution_y = 960, 540
s.render.filepath = '$OUT'
bpy.ops.render.render(write_still=True)
" > /dev/null 2>&1
rm -f "$OUT".png
