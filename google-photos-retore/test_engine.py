"""Builds a made-up Takeout export plus own folders and checks the results."""
import csv, hashlib, io, json, os, shutil, subprocess, sys, tempfile, unittest, zipfile
from pathlib import Path
from PIL import Image, ImageDraw
import google_photos_engine as g

TS = "1561939200"   # 2019-07-01 00:00:00 UTC = 2019-06-30 20:00 in New York
ET = g.find_exiftool(os.environ.get("EXIFTOOL"))
TRICKY = 'Tom &amp; Jerry & co. <b> Say "hi" $5 @home \\n not a break\nsecond line — café 日本'

def pic(seed, fmt="JPEG", size=(320, 240), q=92):
    import random
    r = random.Random(seed); im = Image.new("RGB", size, "white"); d = ImageDraw.Draw(im)
    for _ in range(14):
        x, y = r.random()*size[0], r.random()*size[1]
        d.rectangle([x, y, x+r.random()*size[0]/2, y+r.random()*size[1]/2], fill=tuple(r.randrange(256) for _ in "rgb"))
    b = io.BytesIO(); im.save(b, fmt, **({"quality": q} if fmt in("JPEG","WEBP") else {})); return b.getvalue()

def js(title, ts=TS, **k):
    d = {"title": title, "description": k.pop("description", ""), "photoTakenTime": {"timestamp": ts},
         "geoData": {"latitude": k.pop("lat", 40.5), "longitude": k.pop("lon", -74.25), "altitude": 10.0}}
    if "people" in k: d["people"] = [{"name": n} for n in k.pop("people")]
    d.update(k); return json.dumps(d).encode()

def tags(p, *names):
    o = subprocess.run(ET+["-j","-n","-api","QuickTimeUTC=1",*names,str(p)],capture_output=True)
    return json.loads(o.stdout)[0]

def rows(out, n):
    p = out/"_report"/f"{n}.csv"
    if not p.exists(): return []
    with open(p, encoding="utf-8-sig") as f: return list(csv.DictReader(f))

class T(unittest.TestCase):
    def setUp(self):
        self.t = Path(tempfile.mkdtemp()); (self.t/"in").mkdir()
        self.logs = []
    def tearDown(self): shutil.rmtree(self.t)
    def zip(self, files, n=1):
        with zipfile.ZipFile(self.t/"in"/f"takeout-20261231T000000Z-{n:03d}.zip","w") as z:
            for k,v in files.items(): z.writestr("Takeout/Google Photos/"+k, v)
    def own(self, files, root="own"):
        for k,v in files.items():
            p=self.t/root/k; p.parent.mkdir(parents=True,exist_ok=True); p.write_bytes(v)
    def go(self, own=("own",), run=True, out="out", **k):
        k.setdefault("tz","America/New_York")
        e = g.Engine([self.t/"in"], self.t/out, [self.t/o for o in own if (self.t/o).exists()],
                     exiftool=os.environ.get("EXIFTOOL"), log=self.logs.append, **k)
        try:
            e.plan()
            if run: e.run()
        finally: e.close()
        self.assertEqual(rows(self.t/out,"failed"),[])
        return self.t/out, e.stats

    def test_hawk(self):
        a = pic(1)
        self.zip({"Photos from 2019/1axesd23.jpg": a, "Hawk Watch/1axesd23.jpg": a, "Hawk Watch/metadata.json": b'{"title":"Hawk Watch"}'})
        self.zip({"Photos from 2019/1axesd23.jpg.supplemental-metadata.json": js("1axesd23.jpg",description=TRICKY,people=["Alice & Bob"])}, 2)
        self.own({"Birds/Hawks/awesome-hawk-pic.jpg": a})
        before = hashlib.sha256(a).hexdigest()
        out, s = self.go()
        jpgs=[p.relative_to(out).as_posix() for p in out.rglob("*.jpg")]
        self.assertEqual(jpgs,["Birds/Hawks/awesome-hawk-pic.jpg"])
        t = tags(out/jpgs[0],"-DateTimeOriginal","-OffsetTimeOriginal","-GPSLatitude","-GPSLongitude","-ImageDescription","-Description","-TagsList","-PersonInImage")
        self.assertEqual(t["DateTimeOriginal"],"2019:06:30 20:00:00"); self.assertEqual(t["OffsetTimeOriginal"],"-04:00")
        self.assertAlmostEqual(t["GPSLatitude"],40.5,4); self.assertAlmostEqual(t["GPSLongitude"],-74.25,4)
        self.assertEqual(t["ImageDescription"],TRICKY); self.assertEqual(t["Description"],TRICKY)
        self.assertEqual(sorted(t["TagsList"]),["Albums/Hawk Watch","People/Alice & Bob"])
        self.assertEqual(int((out/jpgs[0]).stat().st_mtime),int(TS))
        self.assertEqual(hashlib.sha256((self.t/"own/Birds/Hawks/awesome-hawk-pic.jpg").read_bytes()).hexdigest(),before)
        # picture itself unchanged
        self.assertEqual(Image.open(out/jpgs[0]).tobytes(), Image.open(io.BytesIO(a)).tobytes())

    def test_names(self):
        L="a_very_long_photo_name_that_google_will_cut_off_2019_01"
        cases={"IMG_1.jpg":"IMG_1.jpg.json","IMG_2.jpg":"IMG_2.jpg.supplemental-metadata.json","IMG_3.jpg":"IMG_3.jpg.supplemental-metadata.json",
          "IMG_3(1).jpg":"IMG_3.jpg.supplemental-metadata(1).json","IMG_4(2).jpg":"IMG_4.jpg(2).json","IMG_5.jpg":"IMG_5.jpg.supplemental-me.json",
          L+".jpg":L[:46]+".json","Screenshot_20190101-120000_Some App.jpg":"Screenshot_20190101-120000_Some App.jpg.suppl.json"}
        f={}
        for i,(m,j) in enumerate(cases.items()):
            f["Photos from 2019/"+m]=pic(100+i); f["Photos from 2019/"+j]=js(m,str(1561939200+i*86400*40))
        f["Photos from 2019/IMG_2-edited.jpg"]=pic(300); f["Photos from 2019/orphan.jpg"]=pic(301)
        self.zip(f); out,s=self.go()
        for i,m in enumerate(cases):
            self.assertEqual(int((out/"Google Photos/Photos from 2019"/m).stat().st_mtime),1561939200+i*86400*40,m)
            self.assertIn("DateTimeOriginal",tags(out/"Google Photos/Photos from 2019"/m,"-DateTimeOriginal"),m)
        self.assertEqual(tags(out/"Google Photos/Photos from 2019/IMG_2-edited.jpg","-DateTimeOriginal"),
            {**tags(out/"Google Photos/Photos from 2019/IMG_2.jpg","-DateTimeOriginal"),"SourceFile":str(out/"Google Photos/Photos from 2019/IMG_2-edited.jpg")})
        self.assertEqual([r["file"].split("/")[-1] for r in rows(out,"no_takeout_details")],["orphan.jpg"])

    def test_never_overwrites(self):
        p=self.t/"x.jpg"; p.write_bytes(pic(5))
        subprocess.run(ET+["-q","-overwrite_original","-DateTimeOriginal=2001:01:01 10:00:00","-GPSLatitude=10","-GPSLatitudeRef=N","-GPSLongitude=20","-GPSLongitudeRef=E","-ImageDescription=mine","-IPTC:Keywords=old1","-IPTC:Keywords=old2",str(p)],check=True)
        a=p.read_bytes(); self.zip({"Photos from 2019/x.jpg":a,"Photos from 2019/x.jpg.json":js("x.jpg",description="google",people=["Bob"])})
        self.own({"mine.jpg":a}); out,s=self.go()
        t=tags(out/"mine.jpg","-DateTimeOriginal","-GPSLatitude","-ImageDescription","-Keywords","-TagsList")
        self.assertEqual((t["DateTimeOriginal"],t["GPSLatitude"],t["ImageDescription"],t["Keywords"]),("2001:01:01 10:00:00",10,"mine",["old1","old2"]))
        self.assertEqual(sorted(t["TagsList"]),["People/Bob","old1","old2"])
        self.assertEqual(sorted(r["what"] for r in rows(out,"kept_yours")),["date","description","location"])

    def test_formats(self):
        f={}; P="Photos from 2019/"
        for ext,fmt in (("png","PNG"),("webp","WEBP"),("gif","GIF"),("bmp","BMP"),("tif","TIFF")):
            f[P+f"a.{ext}"]=pic(ext,fmt); f[P+f"a.{ext}.json"]=js(f"a.{ext}",description="hello")
        f[P+"liar.png"]=pic(9); f[P+"liar.png.json"]=js("liar.png",description="hello")
        f[P+"broken.jpg"]=b"not a picture at all"; f[P+"broken.jpg.json"]=js("broken.jpg",description="hello")
        v=self.t/"v.mp4"
        r=subprocess.run(["ffmpeg","-v","error","-f","lavfi","-i","testsrc=d=1:s=64x64",str(v)])
        vid=v.read_bytes(); f[P+"IMG_9.jpg"]=pic(10); f[P+"IMG_9.jpg.json"]=js("IMG_9.jpg",description="hello"); f[P+"IMG_9.MP4"]=vid
        self.zip(f); out,s=self.go(); d=out/"Google Photos/Photos from 2019"
        for n in ("a.png","a.webp","a.tif","a.gif"):
            t=tags(d/n,"-DateTimeOriginal","-GPSLatitude","-GPSLongitude","-Description"); self.assertTrue(t["DateTimeOriginal"].startswith("2019:06:30 20:00"),n)
            self.assertAlmostEqual(float(t["GPSLongitude"]),-74.25,3,n); self.assertEqual(t["Description"],"hello"); self.assertFalse((d/(n+".xmp")).exists())
        for n in ("a.bmp","liar.png","broken.jpg"):
            t=tags(d/(n+".xmp"),"-DateTimeOriginal","-GPSLongitude","-Description"); self.assertEqual(t["Description"],"hello"); self.assertAlmostEqual(float(t["GPSLongitude"]),-74.25,3)
        self.assertEqual((d/"broken.jpg").read_bytes(),b"not a picture at all")
        t=tags(d/"IMG_9.MP4","-QuickTime:CreateDate","-CreationDate","-GPSLatitude","-GPSLongitude","-Description")
        self.assertEqual(t["CreationDate"],"2019:06:30 20:00:00-04:00"); self.assertAlmostEqual(float(t["GPSLongitude"]),-74.25,3); self.assertEqual(t["Description"],"hello")
        raw=subprocess.run(ET+["-s3","-QuickTime:CreateDate",str(d/"IMG_9.MP4")],capture_output=True,text=True).stdout.strip()
        self.assertEqual(raw,"2019:07:01 00:00:00")   # stored as UTC, as the format requires

    def test_lookalike_dupes_collisions_trash(self):
        a=pic(50,size=(1600,1200)); im=Image.open(io.BytesIO(a)).resize((800,600)); b=io.BytesIO(); im.save(b,"JPEG",quality=60)
        P="Photos from 2019/"
        self.zip({P+"big.jpg":a,P+"big.jpg.json":js("big.jpg"),P+"other.jpg":pic(51),P+"other.jpg.json":js("other.jpg"),
            "A/s.jpg":pic(52),"A/S.JPG":pic(53),P+"gone.jpg":pic(54),P+"gone.jpg.json":js("gone.jpg",trashed=True)})
        self.own({"one/small.jpg":b.getvalue(),"two/copy.jpg":b.getvalue(),"notes.txt":b"x"})
        self.own({"one/small.jpg":pic(60)},"own2/own")
        out,s=self.go(("own","own2"))
        self.assertTrue(rows(out,"look_alikes") and all(r["takeout_file"].endswith("big.jpg") for r in rows(out,"look_alikes")))
        self.assertEqual(len(rows(out,"own_duplicates")),2); self.assertFalse(list(out.rglob("gone.jpg")))
        self.assertTrue((out/"own/one/small.jpg").exists() and (out/"own2/own/one/small.jpg").exists())
        self.assertEqual(sorted(p.name for p in (out/"Google Photos/A").iterdir()),["S (2).JPG","s.jpg"] if (out/"Google Photos/A/S (2).JPG").exists() else ["S.JPG","s (2).jpg"])
        self.assertEqual(s["output_files"],len([p for p in out.rglob("*") if p.suffix.lower()==".jpg"]))

    def test_own_sidecar(self):
        a=pic(70); self.zip({"Photos from 2019/q.jpg":a,"Photos from 2019/q.jpg.json":js("q.jpg",description="google")}); self.own({"q1.jpg":a})
        subprocess.run(ET+["-q","-XMP-dc:Description=my words",str(self.t/"own/q1.jpg.xmp")],check=True)
        out,s=self.go(); t=tags(out/"q1.jpg.xmp","-Description","-DateTimeOriginal"); self.assertEqual(t["Description"],"my words"); self.assertIn("2019:06:30",t["DateTimeOriginal"])
        self.assertEqual(tags(self.t/"own/q1.jpg.xmp","-DateTimeOriginal").get("DateTimeOriginal"),None)

    def test_resume_dryrun_guards(self):
        self.zip({f"Photos from 2019/p{i}.jpg":pic(200+i) for i in range(6)}|{f"Photos from 2019/p{i}.jpg.json":js(f"p{i}.jpg") for i in range(6)})
        out,s=self.go(run=False); self.assertEqual(list(out.rglob("*.jpg")),[])
        e=g.Engine([self.t/"in"],out,exiftool=os.environ.get("EXIFTOOL"),tz="America/New_York",workers=1,log=self.logs.append)
        def prog(stage,d,t):
            if stage=="Saving photos" and d==2: e.cancel.set()
        e.progress=prog; e.plan()
        with self.assertRaises(g.Cancelled): e.run()
        e.close(); self.assertFalse(list(out.rglob("*.gpr-part")))
        out,s=self.go(); self.assertGreaterEqual(s["already_done"],2); self.assertEqual(len(list(out.rglob("*.jpg"))),6)
        for p in out.rglob("*.jpg"): self.assertIn("DateTimeOriginal",tags(p,"-DateTimeOriginal"))
        self.zip({"Photos from 2019/new.jpg":pic(999)},2)
        with self.assertRaises(g.RestoreError): self.go()
        (self.t/"full").mkdir(); (self.t/"full/x").write_text("x")
        with self.assertRaises(g.RestoreError): self.go(out="full")
        with self.assertRaises(g.RestoreError): self.go(out="in/sub")
        real=g.disk_status; g.disk_status=lambda p:{"free":10,"total":1000,"ratio":.01,"low":True}
        try:
            with self.assertRaisesRegex(g.RestoreError,"Not enough space"): self.go(out="out3")
        finally: g.disk_status=real

    def test_bad_zips(self):
        self.zip({"Photos from 2019/a.jpg":pic(1)},1); self.zip({"Photos from 2019/b.jpg":pic(2)},3)
        out,s=self.go(); self.assertTrue(any("002 missing" in r["warning"] for r in rows(out,"warnings")))
        (self.t/"in/takeout-20261231T000000Z-002.zip").write_bytes(b"PK junk")
        with self.assertRaisesRegex(g.RestoreError,"damaged"): self.go(out="o2")
        os.remove(self.t/"in/takeout-20261231T000000Z-002.zip")
        with zipfile.ZipFile(self.t/"in/evil.zip","w") as z: z.writestr("Takeout/Google Photos/../../../../evil/x.jpg",pic(3))
        out,s=self.go(out="o4"); self.assertTrue((out/"Google Photos/evil/x.jpg").exists())

if __name__=="__main__": unittest.main(verbosity=1)
