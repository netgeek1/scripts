"""Builds a made-up Takeout export plus own folders and checks the results."""
import base64, csv, hashlib, io, json, os, shutil, subprocess, sys, tempfile, unittest, zipfile, zlib
from pathlib import Path
from PIL import Image, ImageDraw
import google_photos_engine as g

TS = "1561939200"   # 2019-07-01 00:00:00 UTC = 2019-06-30 20:00 in New York
ET = g.find_exiftool(os.environ.get("EXIFTOOL"))
TRICKY = 'Tom &amp; Jerry & co. <b> Say "hi" $5 @home \\n not a break\nsecond line — café 日本'

MP4 = zlib.decompress(base64.b64decode("""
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"""))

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
        date=lambda n: tags(out/"Google Photos/Photos from 2019"/n,"-DateTimeOriginal")["DateTimeOriginal"]
        self.assertEqual(date("IMG_2-edited.jpg"),date("IMG_2.jpg"))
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
        vid=MP4; f[P+"IMG_9.jpg"]=pic(10); f[P+"IMG_9.jpg.json"]=js("IMG_9.jpg",description="hello"); f[P+"IMG_9.MP4"]=vid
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

    def test_heic(self):
        try:
            import pillow_heif
            pillow_heif.register_heif_opener()
        except Exception as e: self.skipTest(f"HEIC support is not available: {e}")
        a=pic(80,"HEIF"); before=Image.open(io.BytesIO(a)).convert("RGB").tobytes(); P="Photos from 2019/"
        self.zip({P+"IMG_7.HEIC":a,P+"IMG_7.HEIC.supplemental-metadata.json":js("IMG_7.HEIC",description="hello",people=["Al"]),P+"IMG_7.MP4":MP4})
        self.own({"Pets/caf\u00e9 dog.heic":a}); out,s=self.go(); p=out/"Pets/caf\u00e9 dog.heic"
        t=tags(p,"-DateTimeOriginal","-GPSLongitude","-ImageDescription","-TagsList")
        self.assertEqual((t["DateTimeOriginal"],t["ImageDescription"]),("2019:06:30 20:00:00","hello")); self.assertAlmostEqual(t["GPSLongitude"],-74.25,3)
        with Image.open(p) as im: self.assertEqual(im.convert("RGB").tobytes(),before)
        self.assertTrue(tags(out/"Google Photos/Photos from 2019/IMG_7.MP4","-CreationDate")["CreationDate"].startswith("2019:06:30"))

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
        with self.assertRaisesRegex(g.RestoreError,"002 are missing"): self.go()
        self.assertEqual(list((self.t/"out").rglob("*.jpg")),[])
        out,s=self.go(allow_missing=True); self.assertTrue(any("002 missing" in r["warning"] for r in rows(out,"warnings")))
        (self.t/"in/takeout-20261231T000000Z-002.zip").write_bytes(b"PK junk")
        with self.assertRaisesRegex(g.RestoreError,"damaged"): self.go(out="o2")
        os.remove(self.t/"in/takeout-20261231T000000Z-002.zip")
        shutil.copy(self.t/"in/takeout-20261231T000000Z-001.zip",self.t/"in/old photos.zip"); self.logs.clear()
        self.go(out="o3",allow_missing=True)
        self.assertIn("Not a numbered part: old photos.zip: 1 photos and videos, 1 of them also in another zip",self.logs)
        with zipfile.ZipFile(self.t/"in/evil.zip","w") as z: z.writestr("Takeout/Google Photos/../../../../evil/x.jpg",pic(3))
        out,s=self.go(out="o4",allow_missing=True); self.assertTrue((out/"Google Photos/evil/x.jpg").exists())

    def test_messy_pile(self):
        P="Takeout/Google Photos/Photos from 2019/"; a,b,c,d,e=(pic(400+i) for i in range(5))
        def z(path, files):
            p=self.t/"own"/path; p.parent.mkdir(parents=True,exist_ok=True)
            with zipfile.ZipFile(p,"w") as f:
                for k,v in files.items(): f.writestr(k,v)
        self.own({"Birds/hawk.jpg":a,"Dump/broken.zip":b"PK nope","Dump/x.rar":b"Rar!","Dump/notes.txt":b"hi","Dump/app.json":b'{"a":1}',
            "Loose/beach.jpg":c,"Loose/beach.jpg.supplemental-metadata.json":js("beach.jpg",description="beside"),
            "Old/Takeout/Google Photos/Trip/t.jpg":d,"Old/Takeout/Google Photos/Trip/t.jpg.json":js("t.jpg",description="unpacked"),
            "Old/Takeout/Google Photos/Trip/metadata.json":b'{"title":"Trip"}', "Google Photos/mine.jpg":pic(450)})
        z("Dump/takeout-20190101T000000Z-002.zip",{P+"IMG_1.jpg":a,P+"IMG_1.jpg.json":js("IMG_1.jpg",description="from pile"),"Takeout/Drive/scan.jpg":pic(451)})
        z("Dump/wedding.zip",{"wedding/cake.jpg":b,"wedding/cake.jpg.xmp":b"","../../evil.jpg":pic(452),"more.zip":b"PK","__MACOSX/._cake.jpg":b"x"})
        locked=self.t/"own/Dump/locked.zip"; z("Dump/locked.zip",{"secret.jpg":e}); raw=bytearray(locked.read_bytes())
        raw[6]|=1; raw[raw.index(b"PK\x01\x02")+8]|=1; locked.write_bytes(raw)
        before={p:hashlib.sha256(p.read_bytes()).hexdigest() for p in (self.t/"own").rglob("*") if p.is_file()}
        k=g.Engine([],self.t/"out",[self.t/"own"],exiftool=os.environ.get("EXIFTOOL"),tz="America/New_York",log=self.logs.append)
        k.plan(); k.run(); k.close(); out=self.t/"out"; self.assertEqual(rows(out,"failed"),[])
        got=sorted(p.relative_to(out).as_posix() for p in out.rglob("*.jpg"))
        self.assertEqual(got,sorted(["Birds/hawk.jpg","Dump/takeout-20190101T000000Z-002/Takeout/Drive/scan.jpg","Dump/wedding/cake.jpg","Dump/wedding/evil.jpg",
            "Google Photos/Trip/t.jpg","Google Photos/mine.jpg","Loose/beach.jpg"]))
        desc=lambda n: tags(out/n,"-Description").get("Description")
        self.assertEqual([desc(n) for n in ("Birds/hawk.jpg","Loose/beach.jpg","Google Photos/Trip/t.jpg","Dump/wedding/cake.jpg")],["from pile","beside","unpacked",None])
        why={r["file"].replace("\\","/").split("/")[-1]:r["reason"] for r in rows(out,"not_copied")}
        self.assertIn("password",why["locked.zip!secret.jpg"]); self.assertEqual(why["broken.zip"],"damaged zip"); self.assertIn("only .zip",why["x.rar"])
        self.assertEqual(why["wedding.zip!more.zip"],"zip inside a zip"); self.assertIn("app.json",why); self.assertNotIn("beach.jpg.supplemental-metadata.json",why)
        self.assertEqual(k.gaps,[]); self.assertTrue(any("001 missing" in w for w in self.logs))
        self.assertEqual(before,{p:hashlib.sha256(p.read_bytes()).hexdigest() for p in before})

    def test_exports_stay_apart(self):
        P="Takeout/Google Photos/Photos from 2019/"
        for n,ts,seed in (("mine","1561939200",1),("hers","1551939200",2)):
            with zipfile.ZipFile(self.t/"in"/f"{n}.zip","w") as z: z.writestr(P+"IMG_1.jpg",pic(seed)); z.writestr(P+"IMG_1.jpg.json",js("IMG_1.jpg",ts,description=n))
        with zipfile.ZipFile(self.t/"in"/"third.zip","w") as z: z.writestr(P+"IMG_1.jpg",pic(3)); z.writestr(P+"IMG_2.jpg",pic(4))
        with zipfile.ZipFile(self.t/"in"/"fourth.zip","w") as z: z.writestr(P+"IMG_2.jpg.json",js("IMG_2.jpg",description="lent"))
        out,s=self.go(); got={hashlib.sha256(Image.open(p).tobytes()).hexdigest():tags(p,"-Description").get("Description") for p in out.rglob("*.jpg")}
        self.assertEqual([got[hashlib.sha256(Image.open(io.BytesIO(pic(i))).tobytes()).hexdigest()] for i in (1,2,3,4)],["mine","hers",None,"lent"])
        self.assertEqual(len(rows(out,"borrowed_details")),1)

if __name__=="__main__": unittest.main(testRunner=unittest.TextTestRunner(stream=sys.stdout, verbosity=2))
