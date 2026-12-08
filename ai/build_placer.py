"""Build ai/placer/placer.exe (PyInstaller onedir) for shipping with the app.

Users don't have Python, so the installer carries this frozen copy. Run before
`npm run build` whenever placer.py changes:  python ai/build_placer.py
Needs: pip install pyinstaller opencv-python numpy pillow
"""
import glob, os, shutil, subprocess, sys, tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
OUT = os.path.join(HERE, "placer")

# Pulled in by PyInstaller but never used by placer.py (no video, no network,
# no image formats beyond the in-memory screen grab). ~40MB.
PRUNE = [
    "cv2/opencv_videoio_ffmpeg*.dll",
    "PIL/_avif*.pyd", "PIL/_webp*.pyd", "PIL/_imagingtk*.pyd", "PIL/_imagingcms*.pyd",
    "libcrypto-*.dll", "libssl-*.dll", "_ssl.pyd",
]

work = tempfile.mkdtemp(prefix="placer-build-")
try:
    subprocess.check_call([
        sys.executable, "-m", "PyInstaller", "--noconfirm", "--onedir", "--console",
        "--name", "placer", "--distpath", HERE,
        "--workpath", os.path.join(work, "work"), "--specpath", work,
        "--exclude-module", "tkinter", "--exclude-module", "matplotlib",
        "--exclude-module", "scipy", "--exclude-module", "pandas",
        "--exclude-module", "IPython", "--exclude-module", "charset_normalizer",
        os.path.join(HERE, "placer.py"),
    ])
finally:
    shutil.rmtree(work, ignore_errors=True)

internal = os.path.join(OUT, "_internal")
for pat in PRUNE:
    for f in glob.glob(os.path.join(internal, pat)):
        os.remove(f)
        print("pruned", os.path.relpath(f, OUT))

size = sum(os.path.getsize(os.path.join(d, f)) for d, _, fs in os.walk(OUT) for f in fs)
print(f"placer build: {size / 1e6:.0f} MB in {OUT}")
