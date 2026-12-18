"""Run macOS browser regression tests without opening URLs or using personal download history."""
import base64
import json
from pathlib import Path
import shutil
import sqlite3
import subprocess
import tempfile
import zlib

root = Path(__file__).resolve().parents[1]
with tempfile.TemporaryDirectory() as work:
    tmp = Path(work).resolve()
    for name in ('reddit-catalogue.js', 'video-receipts.json'):
        shutil.copyfile(root / 'vendor/image-download-core' / name, tmp / name)
    image = tmp / 'SummerHoliday/Photos/BeforeCaféAfter.png'
    image.parent.mkdir(parents=True)
    shutil.copyfile(root / 'loading.png', image)
    (tmp / 'catalogue').mkdir()
    catalogue = dict(kind='reddit-download-catalogue', schemaVersion=1, subreddit='TestSub',
                     posts={'ab': dict(post=dict(id='ab', subreddit='TestSub'), images=[])})
    (tmp / 'catalogue/reddit-catalogue.json').write_text(json.dumps(catalogue))

    compressor = zlib.compressobj(wbits=-15)
    address = b'photos.example.net/travel%20diary?tag=a+b#last'
    packed = compressor.compress(address) + compressor.flush()
    (tmp / 'compressed.txt').write_text('sz~' + base64.urlsafe_b64encode(packed).decode().rstrip('=') + '~photo.jpg')
    library = json.loads((tmp / 'video-receipts.json').read_text())
    folder = tmp / 'example.org-results--0123456789ab'
    folder.mkdir()
    video = folder / (folder.name + '--clip--abcdef0123.mkv')
    (tmp / (video.stem + ' (2).mkv')).touch()
    (tmp / 'unrelated.mkv').touch()
    db = sqlite3.connect(tmp / library['database'])
    for statement in library['schema']:
        db.execute(statement)
    for i, (path, page) in enumerate([
        (video, 'https://example.org/results?q=abc#video'),
        (tmp / 'unsafe.mkv', 'file:///private/'),
        (tmp / 'changed.mkv', 'https://example.org/'),
        (tmp / 'ambiguous.mkv', 'https://example.org/first'),
        (tmp / 'ambiguous.mkv', 'https://example.org/second'),
    ]):
        path.touch()
        record = dict(path=str(path), pageUrl=page, size=1 if path.name == 'changed.mkv' else 0,
                      title='Midnight Café (Live) [HD]', extractor='Example', url='https://example.org/watch?id=123')
        db.execute(library['save'], ('origin', 'client', '', str(i), json.dumps(record)))
    legacy = tmp / 'legacy.mp4'
    legacy.touch()
    record = dict(path=str(legacy), extractor='Generic', url='https://cdn.example.org/private-stream',
                  pageUrl='https://example.org/old%20album')
    db.execute('INSERT INTO receipts VALUES (?, ?, ?)', ('client', 'legacy', json.dumps(record)))
    db.commit()
    db.close()

    subprocess.run(['xcrun', 'clang', '-fobjc-arc', '-fmodules', '-I.', 'tests/browser.m',
                    'DYImageSearch.m', 'DYMagpieLinks.m', 'DYRedditCatalogue.m', 'DYVideoReceipts.m',
                    '-framework', 'Foundation', '-framework', 'JavaScriptCore', '-framework', 'ImageIO',
                    '-lz', '-lsqlite3', '-o', tmp / 'browser-tests'], cwd=root, check=True)
    subprocess.run([tmp / 'browser-tests', tmp], check=True)
