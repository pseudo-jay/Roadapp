"""Download a balanced training set for the road-hazard frame scorer.

Every image lands in DATA/<class>/ (resized so the long side is 448 px) and
gets a row in DATA/manifest.csv with its source, license and attribution, so
the Certification of Originality can credit everything.

Classes (index order is the model's output order):
    clear_road   normal driving: no hazard (negatives)
    snow_ice     snow, slush or ice on the road surface
    animal       dead (or live) animal on or beside the road
    fallen_tree  tree, log or large branch on the road
    pothole      pothole or broken pavement
    debris       other objects in the lane (boxes, bags, cones, tyres...)

Sources (all reachable without an account):
    Hugging Face  RSCD-1million (MIT), BDD100K weather (BDD100K licence,
                  non-commercial/educational), RoadAnomaly21 / RoadObstacle21
                  (SegmentMeIfYouCan), keremberke/pothole-segmentation
    iNaturalist   observations annotated "Alive or Dead = Dead" (CC licences)
    Wikimedia     Commons categories, best effort (rate-limited)
    Kaggle        optional, when a Kaggle token is configured (see --kaggle)

Usage:  python fetch_data.py --out DATA [--per-class 500]
"""

from __future__ import annotations

import argparse
import csv
import io
import json
import os
import random
import re
import time
import urllib.parse
import urllib.request
import zipfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from PIL import Image

CLASSES = ["clear_road", "snow_ice", "animal", "fallen_tree", "pothole", "debris"]
UA = "ClearRoadsDatasetBuilder/0.1 (NC AI Solve-A-Thon student project)"
HF = "https://huggingface.co"
random.seed(7)


# --------------------------------------------------------------- utilities


def get(url: str, *, tries: int = 5, binary: bool = True, timeout: int = 60):
    """GET with backoff on 429/5xx."""
    delay = 2.0
    for attempt in range(tries):
        try:
            req = urllib.request.Request(url, headers={"User-Agent": UA})
            with urllib.request.urlopen(req, timeout=timeout) as r:
                data = r.read()
                return data if binary else data.decode()
        except urllib.error.HTTPError as e:
            if e.code in (429, 500, 502, 503, 504) and attempt < tries - 1:
                wait = float(e.headers.get("Retry-After") or delay)
                time.sleep(min(wait, 60))
                delay *= 2
                continue
            raise
        except (urllib.error.URLError, TimeoutError):
            if attempt < tries - 1:
                time.sleep(delay)
                delay *= 2
                continue
            raise


def get_json(url: str):
    return json.loads(get(url, binary=False))


class Sink:
    """Saves images and records the manifest."""

    def __init__(self, out: Path):
        self.out = out
        for c in CLASSES:
            (out / c).mkdir(parents=True, exist_ok=True)
        self.path = out / "manifest.csv"
        self.seen: set[str] = set()
        if self.path.exists():
            with self.path.open() as f:
                for row in csv.DictReader(f):
                    self.seen.add(row["file"])
        self.f = self.path.open("a", newline="")
        self.w = csv.writer(self.f)
        if not self.seen:
            self.w.writerow(["file", "class", "source", "license", "attribution", "url"])

    def count(self, cls: str, source: str | None = None) -> int:
        d = self.out / cls
        return sum(
            1 for p in d.iterdir() if source is None or p.name.startswith(source + "_")
        )

    def save(self, data: bytes, cls: str, name: str, source: str, lic: str, attr: str, url: str) -> bool:
        rel = f"{cls}/{source}_{re.sub(r'[^A-Za-z0-9_.-]', '_', name)}"
        rel = rel.rsplit(".", 1)[0] + ".jpg"
        if rel in self.seen:
            return False
        try:
            im = Image.open(io.BytesIO(data)).convert("RGB")
        except Exception:
            return False
        if min(im.size) < 96:
            return False
        im.thumbnail((448, 448))
        im.save(self.out / rel, quality=90)
        self.seen.add(rel)
        self.w.writerow([rel, cls, source, lic, attr, url])
        self.f.flush()
        return True


def hf_files(repo: str) -> list[str]:
    j = get_json(f"{HF}/api/datasets/{repo}")
    return [s["rfilename"] for s in j["siblings"]]


def hf_url(repo: str, path: str) -> str:
    return f"{HF}/datasets/{repo}/resolve/main/{urllib.parse.quote(path)}"


def parallel(fn, items, workers=8):
    with ThreadPoolExecutor(workers) as ex:
        return list(ex.map(fn, items))


# ----------------------------------------------------------------- sources


def rscd(sink: Sink, n: int):
    """RSCD-1million: road-surface crops labelled in the file name. MIT."""
    repo = "rezzzq/RSCD-1million"
    files = [f for f in hf_files(repo) if f.startswith("train/") and f.endswith(".jpg")]
    label = lambda f: re.sub(r"^\d+-?", "", f.rsplit("/", 1)[-1]).rsplit(".", 1)[0]
    plan = {
        "snow_ice": [f for f in files if label(f) in ("fresh_snow", "melted_snow", "ice")],
        "clear_road": [f for f in files if re.match(r"(dry|wet|water)-(asphalt|concrete)", label(f))],
        "pothole": [f for f in files if label(f) in ("dry-asphalt-severe", "dry-concrete-severe")],
    }
    quota = {"snow_ice": n // 2, "clear_road": n // 3, "pothole": n // 5}
    for cls, pool in plan.items():
        random.shuffle(pool)
        pick = pool[: quota[cls]]

        def one(f, cls=cls):
            try:
                sink.save(get(hf_url(repo, f)), cls, f.rsplit("/", 1)[-1], "rscd", "MIT",
                          "RSCD (Zhao et al.), via rezzzq/RSCD-1million", hf_url(repo, f))
            except Exception as e:
                print("  rscd skip", f, e)

        parallel(one, pick)
        print(f"rscd {cls}: {sink.count(cls, 'rscd')}")


def bdd(sink: Sink, n: int):
    """BDD100K dashcam frames by weather label (clear vs snowy)."""
    repo = "dronefreak/BDD100K-Weather-Classification"
    rows = []
    for shard in ("000", "001", "002", "003"):
        meta = get(hf_url(repo, f"data/images/train/shard_{shard}/metadata.jsonl"), binary=False)
        rows += [(shard, json.loads(l)) for l in meta.splitlines() if l.strip()]
    plan = {
        "clear_road": [r for r in rows if r[1]["label"] in ("clear", "overcast", "partly cloudy", "rainy")],
        "snow_ice": [r for r in rows if r[1]["label"] == "snowy"],
    }
    quota = {"clear_road": n * 2 // 3, "snow_ice": n // 2}
    for cls, pool in plan.items():
        random.shuffle(pool)

        def one(r, cls=cls):
            shard, m = r
            path = f"data/images/train/shard_{shard}/{m['file_name']}"
            try:
                sink.save(get(hf_url(repo, path)), cls, m["file_name"], "bdd",
                          "BDD100K license (non-commercial)", "BDD100K (Yu et al. 2020)", hf_url(repo, path))
            except Exception as e:
                print("  bdd skip", path, e)

        parallel(one, pool[: quota[cls]])
        print(f"bdd {cls}: {sink.count(cls, 'bdd')}")


ANIMALS = {"cow", "elephant", "sheep", "dog", "horse", "pig", "bear", "deer", "cat", "goat", "zebra"}
WOOD = {"stump", "axestump", "log", "wood", "branch", "tree"}
SKIP = {"validation", "airplane", "boat", "trailer", "caravan", "carriage", "tractor"}


def segment_me(sink: Sink):
    """RoadAnomaly21 / RoadObstacle21: real objects on roads, named in the file."""
    repo = "kumuji/roadanomaly21_roadobstacle21"
    files = [f for f in hf_files(repo) if "/images/" in f and f.lower().endswith((".jpg", ".png", ".webp"))]

    def cls_of(f):
        tokens = set(re.split(r"[_\-\d.]+", f.rsplit("/", 1)[-1].lower()))
        if tokens & SKIP:
            return None
        if tokens & ANIMALS:
            return "animal"
        if tokens & WOOD:
            return "fallen_tree"
        return "debris"

    def one(f):
        c = cls_of(f)
        if not c:
            return
        try:
            sink.save(get(hf_url(repo, f)), c, f.rsplit("/", 1)[-1], "smiyc",
                      "see dataset LICENSE (research)", "SegmentMeIfYouCan (Chan et al. 2021)", hf_url(repo, f))
        except Exception as e:
            print("  smiyc skip", f, e)

    parallel(one, files)
    for c in ("animal", "fallen_tree", "debris"):
        print(f"smiyc {c}: {sink.count(c, 'smiyc')}")


def potholes(sink: Sink, n: int):
    repo = "keremberke/pothole-segmentation"
    z = zipfile.ZipFile(io.BytesIO(get(hf_url(repo, "data/train.zip"), timeout=300)))
    names = [x for x in z.namelist() if x.lower().endswith((".jpg", ".jpeg", ".png"))]
    random.shuffle(names)
    for x in names[:n]:
        sink.save(z.read(x), "pothole", x.rsplit("/", 1)[-1], "roboflow", "CC BY 4.0",
                  "Pothole Segmentation (Roboflow), via keremberke/pothole-segmentation", hf_url(repo, "data/train.zip"))
    print(f"roboflow pothole: {sink.count('pothole', 'roboflow')}")


def inaturalist(sink: Sink, n: int):
    """Observations annotated Alive or Dead = Dead (term 17, value 19)."""
    base = "https://api.inaturalist.org/v1/observations"
    lic = "cc0,cc-by,cc-by-nc,cc-by-sa,cc-by-nc-sa"
    # White-tailed deer first (most NC roadkill), then other mammals.
    for taxon, want in ((42223, n * 2 // 3), (40151, n)):
        page = 1
        while sink.count("animal", "inat") < want and page <= 15:
            q = (f"{base}?taxon_id={taxon}&term_id=17&term_value_id=19&photos=true"
                 f"&photo_license={lic}&quality_grade=research&per_page=100&page={page}&order_by=votes")
            try:
                res = get_json(q)["results"]
            except Exception as e:
                print("  inat page fail", e)
                break
            if not res:
                break
            jobs = []
            for o in res:
                p = o["photos"][0]
                url = p["url"].replace("square.", "medium.")
                attr = p.get("attribution", "iNaturalist observer")
                jobs.append((url, f"{o['id']}.jpg", p.get("license_code") or "cc", attr))

            def one(j):
                url, name, lc, attr = j
                try:
                    sink.save(get(url), "animal", name, "inat", lc, attr, url)
                except Exception as e:
                    print("  inat skip", url, e)

            parallel(one, jobs)
            page += 1
            time.sleep(1.2)  # iNaturalist asks for <= 1 request/second
        print(f"inat animal (taxon {taxon}): {sink.count('animal', 'inat')}")


def commons(sink: Sink, n: int):
    """Wikimedia Commons, best effort: it rate-limits shared IPs hard."""
    cats = {
        "fallen_tree": ["Fallen trees on roads", "Fallen trees", "Trees fallen on roads", "Storm damage to trees"],
        "animal": ["Roadkill", "Roadkills of deer"],
        "debris": ["Road debris", "Debris on roads"],
    }
    api = "https://commons.wikimedia.org/w/api.php"
    for cls, names in cats.items():
        for cat in names:
            if sink.count(cls, "commons") >= n:
                break
            q = (f"{api}?action=query&generator=categorymembers&gcmtitle=Category:{urllib.parse.quote(cat)}"
                 "&gcmtype=file&gcmlimit=200&prop=imageinfo&iiprop=url|extmetadata&iiurlwidth=512&format=json")
            try:
                pages = get_json(q).get("query", {}).get("pages", {})
            except Exception as e:
                print(f"  commons {cat}: {e}")
                continue
            for p in pages.values():
                info = (p.get("imageinfo") or [{}])[0]
                url = info.get("thumburl")
                if not url or not p["title"].lower().endswith((".jpg", ".jpeg", ".png")):
                    continue
                meta = info.get("extmetadata", {})
                lic = meta.get("LicenseShortName", {}).get("value", "see Commons")
                artist = re.sub("<[^>]+>", "", meta.get("Artist", {}).get("value", "Wikimedia Commons"))
                try:
                    sink.save(get(url), cls, p["title"].split(":", 1)[-1], "commons", lic,
                              f"{artist} / Wikimedia Commons", info.get("descriptionurl", url))
                except Exception as e:
                    print("  commons skip", e)
                time.sleep(0.5)
            print(f"commons {cls} ({cat}): {sink.count(cls, 'commons')}")


def kaggle(sink: Sink, slugs: list[str], n: int):
    """Optional: Kaggle datasets as owner/name:class. Needs a token configured
    as a network secret for www.kaggle.com (the proxy adds it)."""
    for spec in slugs:
        slug, cls = spec.rsplit(":", 1)
        url = f"https://www.kaggle.com/api/v1/datasets/download/{slug}"
        try:
            z = zipfile.ZipFile(io.BytesIO(get(url, timeout=600)))
        except Exception as e:
            print(f"  kaggle {slug}: {e}")
            continue
        names = [x for x in z.namelist() if x.lower().endswith((".jpg", ".jpeg", ".png"))]
        random.shuffle(names)
        for x in names[:n]:
            sink.save(z.read(x), cls, slug.replace("/", "_") + "_" + x.rsplit("/", 1)[-1], "kaggle",
                      "see Kaggle dataset page", f"Kaggle: {slug}", f"https://www.kaggle.com/datasets/{slug}")
        print(f"kaggle {slug} -> {cls}: {sink.count(cls, 'kaggle')}")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", type=Path, required=True)
    ap.add_argument("--per-class", type=int, default=500)
    ap.add_argument("--only", nargs="*", help="run only these sources")
    ap.add_argument("--kaggle", nargs="*", default=[], help="owner/dataset:class ...")
    a = ap.parse_args()
    sink = Sink(a.out)
    n = a.per_class
    steps = {
        "rscd": lambda: rscd(sink, n),
        "bdd": lambda: bdd(sink, n),
        "smiyc": lambda: segment_me(sink),
        "potholes": lambda: potholes(sink, n // 2),
        "inat": lambda: inaturalist(sink, n),
        "commons": lambda: commons(sink, n // 2),
        "kaggle": lambda: kaggle(sink, a.kaggle, n),
    }
    for name, fn in steps.items():
        if a.only and name not in a.only:
            continue
        print(f"== {name}")
        try:
            fn()
        except Exception as e:  # one source failing must not stop the rest
            print(f"  {name} failed: {e}")
    print({c: sink.count(c) for c in CLASSES})


if __name__ == "__main__":
    main()
