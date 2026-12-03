#!/usr/bin/env python3
"""
Litto3D (Shom-IGN) -> tuiles de profondeurs pour Marwindapp.

Entrée : les fichiers .asc du « MNT qualifié » Litto3D (Lambert 93, altitudes IGN69, en m),
         tels qu'ils sortent du zip téléchargé sur diffusion.shom.fr (sous-dossiers acceptés).
Sortie : litto3d/index.json + litto3d/t/<ilat>_<ilon>.bin
         Chaque tuile couvre 0,01° x 0,01° (WGS84) en 200 x 200 mailles (~5,5 m N-S, ~3,7 m E-O),
         lignes du nord au sud, Int16 little-endian compressé gzip,
         valeur = altitude par rapport au ZÉRO HYDROGRAPHIQUE en décimètres
         (négatif = sous l'eau à marée basse, positif = découvre / terre), -32768 = pas de donnée.
         C'est la même convention que les blocs EMODnet de l'appli (profondeurs négatives, rapportées au ZH ≈ PBMA).

Conversion verticale : profondeur_ZH = altitude_IGN69 - zh_IGN69, où zh_IGN69 (négatif) est la cote du zéro
hydrographique dans le repère IGN69, interpolée entre les ports de référence (pondération 1/d²).
Le tableau PORTS ci-dessous est PROVISOIRE (valeurs approchées, ±0,2 m) : le remplacer par les
Références Altimétriques Maritimes du Shom (data.gouv.fr, Licence Ouverte 2.0) avec --ram ram.csv
(colonnes : nom;lat;lon;zh_ign69).

Usage : python3 tools/litto3d_tiles.py DOSSIER_ASC [--out litto3d] [--ram ram.csv] [--keep-land 30]
"""
import argparse, glob, gzip, json, math, os, sys
import numpy as np
from pyproj import Transformer

TILE, N = 0.01, 200            # tuile de 0,01° découpée en 200 mailles
RES = TILE / N
NONE = -32768

# Cote approximative du ZH dans IGN69 (m). PROVISOIRE : à remplacer par le RAM du Shom (--ram).
PORTS = [
    ("Saint-Malo", 48.640, -2.028, -6.29), ("Cancale", 48.673, -1.851, -6.60), ("Erquy", 48.637, -2.468, -5.95),
    ("Le Légué", 48.530, -2.730, -6.10), ("Saint-Quay-Portrieux", 48.650, -2.820, -5.80), ("Paimpol", 48.790, -3.045, -5.65),
    ("Perros-Guirec", 48.817, -3.440, -5.05), ("Roscoff", 48.718, -3.966, -4.92), ("Brest", 48.383, -4.495, -3.64),
    ("Concarneau", 47.873, -3.910, -2.88), ("Lorient", 47.710, -3.360, -2.85), ("Port-Navalo", 47.548, -2.917, -2.98),
    ("Le Crouesty", 47.542, -2.896, -3.04), ("Saint-Nazaire", 47.267, -2.200, -3.20),
]

def load_ram(path):
    out = []
    with open(path, encoding="utf-8-sig") as f:
        for ln in f:
            p = [x.strip() for x in ln.replace(",", ";").split(";")]
            try: out.append((p[0], float(p[1]), float(p[2]), float(p[3])))
            except (ValueError, IndexError): continue
    if not out: sys.exit("RAM vide ou illisible : " + path)
    return out

def zh_at(lat, lon, ports):
    """Cote du ZH (IGN69) interpolée, vectorisée."""
    num = np.zeros_like(lat); den = np.zeros_like(lat)
    for _, plat, plon, z in ports:
        d2 = ((lat - plat) * 111.32) ** 2 + ((lon - plon) * 111.32 * math.cos(math.radians(plat))) ** 2 + 0.25
        w = 1.0 / d2; num += w * z; den += w
    return num / den

def read_asc(path):
    hdr = {}
    with open(path, "rb") as f:
        for _ in range(6):
            pos = f.tell(); ln = f.readline().split()
            if not ln or not ln[0][:1].isalpha(): f.seek(pos); break
            hdr[ln[0].decode().lower()] = float(ln[1])
        a = np.loadtxt(f, dtype=np.float32)
    nc, nr, cs = int(hdr["ncols"]), int(hdr["nrows"]), hdr["cellsize"]
    x0 = hdr.get("xllcorner", hdr.get("xllcenter", 0) - cs / 2)
    y0 = hdr.get("yllcorner", hdr.get("yllcenter", 0) - cs / 2)
    nd = hdr.get("nodata_value", -99999)
    a = a.reshape(nr, nc); a[a == nd] = np.nan; a[a < -1000] = np.nan
    return dict(a=a, x0=x0, y0=y0, cs=cs, nr=nr, nc=nc)

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("src"); ap.add_argument("--out", default="litto3d"); ap.add_argument("--ram")
    ap.add_argument("--keep-land", type=float, default=30.0, help="altitudes au-dessus (m ZH) ignorées : la terre ferme n'intéresse pas l'appli")
    o = ap.parse_args()
    ports = load_ram(o.ram) if o.ram else PORTS
    files = sorted(glob.glob(os.path.join(o.src, "**", "*.asc"), recursive=True))
    if any("MNT5M" in os.path.basename(f).upper() for f in files):     # zip Shom : on garde le MNT 5 m (pas le 1 m)
        files = [f for f in files if "MNT5M" in os.path.basename(f).upper()]
    if not files: sys.exit("Aucun fichier .asc trouvé dans " + o.src)
    print(f"{len(files)} fichiers ASC, {len(ports)} ports de référence{' (RAM)' if o.ram else ' (tableau PROVISOIRE)'}")

    # 1) index des dalles Lambert 93 par emprise
    dal = []
    for p in files:
        d = read_asc(p); d["x1"] = d["x0"] + d["nc"] * d["cs"]; d["y1"] = d["y0"] + d["nr"] * d["cs"]; dal.append(d)
    to_ll = Transformer.from_crs("EPSG:2154", "EPSG:4326", always_xy=True)
    to_l93 = Transformer.from_crs("EPSG:4326", "EPSG:2154", always_xy=True)
    xs = [d["x0"] for d in dal] + [d["x1"] for d in dal]; ys = [d["y0"] for d in dal] + [d["y1"] for d in dal]
    lo, la = to_ll.transform([min(xs), max(xs), min(xs), max(xs)], [min(ys), min(ys), max(ys), max(ys)])
    ilat0, ilat1 = math.floor(min(la) / TILE), math.floor(max(la) / TILE)
    ilon0, ilon1 = math.floor(min(lo) / TILE), math.floor(max(lo) / TILE)
    # grille de dalles pour une recherche rapide (taille de dalle la plus fréquente, 1 km en général)
    step = max(set(round(d["x1"] - d["x0"]) for d in dal), key=[round(d["x1"] - d["x0"]) for d in dal].count)
    grid = {}
    for k, d in enumerate(dal):
        for gx in range(int(d["x0"] // step), int(math.ceil(d["x1"] / step))):
            for gy in range(int(d["y0"] // step), int(math.ceil(d["y1"] / step))): grid.setdefault((gx, gy), []).append(k)

    os.makedirs(os.path.join(o.out, "t"), exist_ok=True)
    keys, cells = [], 0
    jj, ii = np.meshgrid(np.arange(N), np.arange(N), indexing="ij")
    for ilat in range(ilat0, ilat1 + 1):
        for ilon in range(ilon0, ilon1 + 1):
            lat = (ilat + 1) * TILE - (jj + 0.5) * RES; lon = ilon * TILE + (ii + 0.5) * RES
            x, y = to_l93.transform(lon, lat); x = np.asarray(x); y = np.asarray(y)
            gx = (x // step).astype(np.int64); gy = (y // step).astype(np.int64)
            ks = set()
            for c in set(zip(gx.ravel()[::97].tolist(), gy.ravel()[::97].tolist())) | {(gx.min(), gy.min()), (gx.max(), gy.max()), (gx.min(), gy.max()), (gx.max(), gy.min())}:
                ks.update(grid.get(c, []))
            if not ks: continue
            alt = np.full((N, N), np.nan, np.float32)
            for k in ks:
                d = dal[k]; c = np.floor((x - d["x0"]) / d["cs"]).astype(np.int64); r = np.floor((d["y1"] - y) / d["cs"]).astype(np.int64)
                m = (c >= 0) & (c < d["nc"]) & (r >= 0) & (r < d["nr"]) & np.isnan(alt)
                if m.any(): alt[m] = d["a"][r[m], c[m]]
            ok = ~np.isnan(alt)
            if not ok.any(): continue
            dep = alt - zh_at(lat, lon, ports)                       # altitude rapportée au ZH
            ok &= dep <= o.keep_land
            if not ok.any(): continue
            v = np.full((N, N), NONE, np.int16); v[ok] = np.clip(np.round(dep[ok] * 10), -32000, 32000).astype(np.int16)
            k = f"{ilat}_{ilon}"
            with open(os.path.join(o.out, "t", k + ".bin"), "wb") as f: f.write(gzip.compress(v.astype("<i2").tobytes(), 9))
            keys.append(k); cells += int(ok.sum())
    idx = dict(v=1, tile=TILE, n=N, res=RES, tiles=sorted(keys), zh="RAM Shom" if o.ram else "provisoire",
               cite="Litto3D® Bretagne 2018-2021 © Shom - IGN, Licence Ouverte 2.0")
    with open(os.path.join(o.out, "index.json"), "w") as f: json.dump(idx, f, separators=(",", ":"))
    print(f"{len(keys)} tuiles écrites dans {o.out}/ ({cells} mailles utiles)")

if __name__ == "__main__":
    main()
