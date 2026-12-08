"""AI Placement: find the map on screen and turn saved spots into screen pixels.

How it works
1. SIFT keypoints (rotation/scale invariant image features) on the screen and on
   each reference shot of the map; matched with a ratio test.
2. MAGSAC++ fits a homography (a full perspective transform, so the camera tilt
   and zoom are handled, not just rotation). Each reference is tried and the one
   with the most inliers wins.
3. Each predicted spot is snapped to the centre of the thing it should land on,
   found by colour: "pad" = desaturated light blue (the path is much more
   saturated), "red" = the red gate squares (the pink arrows are excluded by
   hue). The centre is the peak of the mask's distance transform, so a click
   lands in the middle even if the fit is a few pixels off.

Usage
  python placer.py --map metaverse-madness [--group pads|buzzer] [--file shot.png]
                   [--debug dbg.png] [--out out.txt]
Spots come in named groups per map (maps/<map>.json), each with its snap kind.
Output: "ok|<ref>|<inliers>|<ms>" (or "fail|reason"), then one "x,y" per spot.
"""
import argparse, json, os, sys, time
import cv2
import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
# Default maps folder: next to the script (dev). The bundled placer.exe lives in
# ai/placer/, with the maps in ai/maps; the macro always passes --maps anyway.
MAPS_DIR = os.path.join(HERE, "maps")
if getattr(sys, "frozen", False):
    MAPS_DIR = os.path.join(os.path.dirname(os.path.dirname(sys.executable)), "maps")
WORK_H = 720          # matching runs at this height (speed); spots scaled back
MIN_INLIERS = 25


def load_image(path):
    return cv2.imdecode(np.fromfile(path, np.uint8), cv2.IMREAD_COLOR)


def grab_screen():
    import ctypes
    from PIL import ImageGrab
    try:
        ctypes.windll.user32.SetProcessDPIAware()
    except Exception:
        pass
    im = ImageGrab.grab()
    return cv2.cvtColor(np.array(im), cv2.COLOR_RGB2BGR)


def ui_mask(h, w):
    """Ignore the top bar, the hero cards, and the top-left status panel."""
    m = np.full((h, w), 255, np.uint8)
    m[: int(h * 0.10)] = 0
    m[int(h * 0.86):] = 0
    m[: int(h * 0.15), : int(w * 0.2)] = 0
    m[int(h * 0.70):, int(w * 0.84):] = 0    # Windows toasts
    return m


def to_work(im):
    s = WORK_H / im.shape[0]
    return cv2.resize(im, (int(round(im.shape[1] * s)), WORK_H), interpolation=cv2.INTER_AREA), s


SIFT = cv2.SIFT_create(nfeatures=5000)


def features(im):
    g = cv2.cvtColor(im, cv2.COLOR_BGR2GRAY)
    return SIFT.detectAndCompute(g, ui_mask(*g.shape))


def pad_mask(im):
    h = im.shape[0]
    hsv = cv2.cvtColor(im, cv2.COLOR_BGR2HSV)
    m = cv2.inRange(hsv, (88, 35, 140), (112, 125, 255))
    m &= ui_mask(*m.shape)
    k = max(3, int(h / 160)) | 1
    se = cv2.getStructuringElement(cv2.MORPH_ELLIPSE, (k, k))
    m = cv2.morphologyEx(m, cv2.MORPH_CLOSE, se)
    m = cv2.morphologyEx(m, cv2.MORPH_OPEN, se)
    return m


def red_mask(im):
    """Red gate squares: hue wraps at red, so 0-7 and 172-179; pink arrows sit ~166."""
    h = im.shape[0]
    hsv = cv2.cvtColor(im, cv2.COLOR_BGR2HSV)
    m = cv2.inRange(hsv, (0, 130, 90), (7, 255, 255)) | cv2.inRange(hsv, (172, 130, 90), (179, 255, 255))
    m &= ui_mask(*m.shape)
    k = max(3, int(h / 220)) | 1
    m = cv2.morphologyEx(m, cv2.MORPH_CLOSE, cv2.getStructuringElement(cv2.MORPH_RECT, (k, k)))
    return m


SNAP_MASKS = {"pad": pad_mask, "red": red_mask}


def snap(points, im, kind="pad"):
    """Move each point to the centre of the blob it's on (or nearest within R)."""
    h = im.shape[0]
    if kind not in SNAP_MASKS:
        return [(px, py, False) for px, py in points]
    m = SNAP_MASKS[kind](im)
    dt = cv2.distanceTransform(m, cv2.DIST_L2, 5)
    dt = cv2.GaussianBlur(dt, (0, 0), 1.5)
    R = int(h * 0.05)
    ys, xs = np.nonzero(m)
    out = []
    for (px, py) in points:
        x, y = int(round(px)), int(round(py))
        if not (0 <= x < im.shape[1] and 0 <= y < h) or len(xs) == 0:
            out.append((px, py, False)); continue
        if m[y, x] == 0:
            d2 = (xs - x) ** 2 + (ys - y) ** 2
            i = int(np.argmin(d2))
            if d2[i] > R * R:
                out.append((px, py, False)); continue
            x, y = int(xs[i]), int(ys[i])
        # hill-climb the distance transform to the pad centre
        for _ in range(400):
            y0, y1, x0, x1 = max(0, y - 1), min(h, y + 2), max(0, x - 1), min(im.shape[1], x + 2)
            win = dt[y0:y1, x0:x1]
            j = np.unravel_index(int(np.argmax(win)), win.shape)
            ny, nx = y0 + j[0], x0 + j[1]
            if win[j] <= dt[y, x] + 1e-6:
                break
            x, y = nx, ny
        # don't let a snap run away to a different, far pad
        if (x - px) ** 2 + (y - py) ** 2 > (R * 1.5) ** 2:
            out.append((px, py, False)); continue
        out.append((float(x), float(y), True))
    return out


def load_refs(map_name, groups):
    """groups: list of spot-group names. Spots of all groups are concatenated in
    that order (one match serves them all); returns refs + a snap kind per spot."""
    with open(os.path.join(MAPS_DIR, map_name + ".json"), encoding="utf-8") as f:
        cfg = json.load(f)
    for g in groups:
        if g not in cfg.get("groups", {}):
            raise ValueError(f"no spot group '{g}' for {map_name}")
    kinds = []
    refs = []
    for r in cfg["refs"]:
        if any(g not in r["spots"] for g in groups):
            continue
        im = load_image(os.path.join(MAPS_DIR, r["image"]))
        wim, s = to_work(im)
        kp, des = features(wim)
        pts, kinds = [], []
        for g in groups:
            pts += r["spots"][g]
            kinds += [cfg["groups"][g].get("snap", "none")] * len(r["spots"][g])
        spots = np.float32(pts) * s
        refs.append({"name": r["image"], "kp": kp, "des": des, "spots": spots})
    if not refs:
        raise ValueError(f"no reference has all of: {', '.join(groups)}")
    return refs, kinds


def match(screen, refs):
    wim, s = to_work(screen)
    kp, des = features(wim)
    bf = cv2.BFMatcher(cv2.NORM_L2)
    best = None
    for r in refs:
        if des is None or len(kp) < 10:
            break
        pairs = bf.knnMatch(r["des"], des, k=2)
        good = [a for a, b in (p for p in pairs if len(p) == 2) if a.distance < 0.8 * b.distance]
        if len(good) < 8:
            continue
        src = np.float32([r["kp"][g.queryIdx].pt for g in good])
        dst = np.float32([kp[g.trainIdx].pt for g in good])
        H, inl = cv2.findHomography(src, dst, cv2.USAC_MAGSAC, 4.0, maxIters=10000, confidence=0.999)
        if H is None:
            continue
        n = int(inl.sum())
        if best is None or n > best["inliers"]:
            best = {"ref": r, "H": H, "inliers": n, "dst": dst[inl.ravel() > 0]}
    if best is None:
        return None
    sp = cv2.perspectiveTransform(best["ref"]["spots"].reshape(-1, 1, 2), best["H"]).reshape(-1, 2) / s
    best["spots"] = sp
    best["matched"] = best["dst"] / s
    return best


def sane(H, shape):
    """Reject degenerate fits: the map can't be mirrored or squashed flat."""
    det = H[0, 0] * H[1, 1] - H[0, 1] * H[1, 0]
    return det > 0.05 and abs(H[2, 0]) < 0.01 and abs(H[2, 1]) < 0.01


def hand_state(im):
    """Is a hero card selected (hero "in hand")? The selected hotbar card
    rises and its light-grey frame moves up, so find each card's bottom
    frame edge and compare it with the others. Returns (state, slot, info):
    state 1 = a card is raised (slot = its 1-based position), 0 = none,
    None = hotbar not found."""
    h, w = im.shape[:2]
    y0 = int(h * 0.82)
    band = im[y0:, int(w * 0.1): int(w * 0.9)].astype(np.int16)
    mn, mx = band.min(axis=2), band.max(axis=2)
    grey = ((mn >= 90) & (mx <= 230) & (mx - mn <= 40)).astype(np.uint8)
    grey = cv2.morphologyEx(grey, cv2.MORPH_CLOSE, np.ones((1, 7), np.uint8))
    runs = []                                   # (y, x0, x1)
    for y in range(grey.shape[0]):
        row = np.concatenate(([0], grey[y], [0]))
        d = np.diff(row)
        for a, b in zip(np.where(d == 1)[0], np.where(d == -1)[0]):
            if b - a >= w * 0.04:
                runs.append((y, a, b))
    if not runs:
        return None, 0, "no frame lines"
    # Frame edges span the whole card; art and text don't. Card width =
    # the most common long run width.
    widths = np.array([b - a for _, a, b in runs])
    hist = np.bincount(widths // 4)
    cw = (int(hist.argmax()) * 4) + 2
    edges = [(y, a, b) for y, a, b in runs if abs((b - a) - cw) <= cw * 0.12]
    cards = []                                  # [x0, ys]
    for y, a, b in edges:
        for c in cards:
            if abs(a - c[0]) <= cw * 0.3:
                c[1].append(y)
                break
        else:
            cards.append([a, [y]])
    cards.sort(key=lambda c: c[0])
    if len(cards) < 3:
        return None, 0, f"{len(cards)} cards"
    # Resting cards share one top-edge row and one bottom-edge row (cards are
    # about as tall as wide). A selected card sits ~10% of its height higher.
    ys = [y for c in cards for y in c[1]]
    lo, hi = min(ys), max(ys)
    def mode(v):
        return int(np.bincount(v).argmax()) if v else None
    rest_top = mode([y for y in ys if y < hi - cw * 0.5])
    rest_bot = mode([y for y in ys if y > lo + cw * 0.5])
    tol = max(2, int(cw * 0.025))
    raised = []
    for i, c in enumerate(cards):
        at_rest = up = 0
        for y in c[1]:
            for r in (rest_top, rest_bot):
                if r is None:
                    continue
                if abs(y - r) <= tol:
                    at_rest += 1
                elif r - cw * 0.2 <= y < r - tol:
                    up += 1
        if up > at_rest:
            raised.append(i)
    info = f"w{cw} rest {rest_top}/{rest_bot} " + " ".join(
        f"{c[0]}:{','.join(str(y) for y in sorted(set(c[1])))}" for c in cards)
    if raised:
        return 1, raised[0] + 1, info
    return 0, 0, info


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--map", default="metaverse-madness")
    ap.add_argument("--group", default="pads", help="spot group, or several: heroes,buzzer")
    ap.add_argument("--maps", default="", help="maps folder (default: next to placer)")
    ap.add_argument("--file", default="")
    ap.add_argument("--debug", default="")
    ap.add_argument("--out", default="")
    ap.add_argument("--nosnap", action="store_true")
    ap.add_argument("--hand", action="store_true", help="only report whether a hero card is selected")
    a = ap.parse_args()

    def emit(text):
        if a.out:
            with open(a.out, "w", encoding="utf-8") as f:
                f.write(text)
        else:
            sys.stdout.write(text + "\n")

    if a.hand:
        try:
            st, slot, info = hand_state(load_image(a.file) if a.file else grab_screen())
            emit(f"hand|{'?' if st is None else st}|{slot}|{info}")
        except Exception as e:
            emit(f"hand|?|0|{type(e).__name__}: {e}")
        return

    global MAPS_DIR
    if a.maps:
        MAPS_DIR = a.maps
    try:
        t0 = time.time()
        screen = load_image(a.file) if a.file else grab_screen()
        refs, kinds = load_refs(a.map, [g.strip() for g in a.group.split(",") if g.strip()])
        res = match(screen, refs)
        ms = int((time.time() - t0) * 1000)
        if res is None or res["inliers"] < MIN_INLIERS or not sane(res["H"], screen.shape):
            n = 0 if res is None else res["inliers"]
            emit(f"fail|map not found ({n} matches)|{ms}ms")
            if a.debug:
                cv2.imwrite(a.debug, screen)
            return
        if a.nosnap:
            pts = [(x, y, False) for x, y in res["spots"]]
        else:
            pts = [snap([sp], screen, k)[0] for sp, k in zip(res["spots"], kinds)]
        lines = [f"ok|{res['ref']['name']}|{res['inliers']}|{ms}ms"]
        lines += [f"{int(round(x))},{int(round(y))}" for x, y, _ in pts]
        emit("\n".join(lines))
        if a.debug:
            out = screen.copy()
            for x, y in res["matched"]:
                cv2.circle(out, (int(x), int(y)), 3, (0, 255, 255), -1)
            for i, ((x, y, snapped), (rx, ry)) in enumerate(zip(pts, res["spots"])):
                cv2.line(out, (int(rx), int(ry)), (int(x), int(y)), (255, 0, 255), 2)
                cv2.circle(out, (int(x), int(y)), 18, (0, 255, 0) if snapped else (0, 140, 255), 3)
                cv2.putText(out, str(i + 1), (int(x) + 18, int(y) - 18), cv2.FONT_HERSHEY_SIMPLEX, 1.0, (0, 255, 0), 2)
            cv2.imwrite(a.debug, out)
    except Exception as e:
        emit(f"fail|{type(e).__name__}: {e}")


if __name__ == "__main__":
    main()
