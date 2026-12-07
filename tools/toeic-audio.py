# 多益聽力音檔：把 banks/sage.json 裡每一題的聽力腳本（q.say）預先做成自然的英文語音 mp3，
# 放在 audio/toeic/<指紋>.mp3。網站播放時先找這個音檔，找不到才退回手機內建朗讀。
#
# 語音引擎：Kokoro-82M（開源、Apache-2.0 授權，可商用，不用 API 金鑰、不用錢，在自己電腦上跑）
#   pip install kokoro-onnx soundfile        （還需要 ffmpeg）
#   模型檔（約 350MB，放 tools/kokoro/，不進 git）：
#   https://github.com/thewh1teagle/kokoro-onnx/releases/download/model-files-v1.0/kokoro-v1.0.onnx
#   https://github.com/thewh1teagle/kokoro-onnx/releases/download/model-files-v1.0/voices-v1.0.bin
# 用法：python3 tools/toeic-audio.py   （已經有的音檔會跳過；腳本改了會產生新檔，並刪掉沒用到的舊檔）
#      之後跑 node tools/build-site.js
#
# 指紋：腳本文字的 FNV-1a 32 位元（以 UTF-16 計算），和 index.html 的 sayKey() 一樣，兩邊要一起改。
import json, os, re, subprocess, sys, tempfile, random
import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.join(HERE, '..')
OUT = os.path.join(ROOT, 'audio', 'toeic')
MODEL = os.environ.get('KOKORO_DIR', os.path.join(HERE, 'kokoro'))

def say_key(text):
    h = 0x811c9dc5
    b = text.encode('utf-16-le')
    for i in range(0, len(b), 2):
        h ^= b[i] | (b[i + 1] << 8)
        h = (h * 0x01000193) & 0xffffffff
    return '%08x' % h

# 真的多益會混美國、英國口音。對話用一男一女，一組一種口音；獨白（Part 2 問句、Part 4 短講）用一個人。
PAIRS = [('af_heart', 'am_michael', 'en-us'), ('bf_emma', 'bm_george', 'en-gb'), ('af_bella', 'am_fenrir', 'en-us')]
FEMALE = [('af_heart', 'en-us'), ('bf_emma', 'en-gb'), ('af_bella', 'en-us')]
MALE = [('am_michael', 'en-us'), ('bm_george', 'en-gb'), ('am_fenrir', 'en-us')]
FEMALE_NAMES = {'karen', 'linda', 'amy', 'susan', 'julie', 'helen', 'lisa', 'emily', 'sarah', 'anna', 'mary', 'jenny', 'kate'}
MALE_NAMES = {'paul', 'tom', 'mark', 'john', 'david', 'mike', 'james', 'peter', 'kevin', 'brian', 'steve'}

def collect():
    d = json.load(open(os.path.join(ROOT, 'banks', 'sage.json'), encoding='utf-8'))
    found = []
    def walk(o):
        if isinstance(o, list):
            # 題目是 [題目, 選項, 正解, 解析, 圖, 聽力腳本]
            if len(o) >= 6 and isinstance(o[0], str) and isinstance(o[1], list) and isinstance(o[5], str) and o[5].strip():
                found.append(o[5])
            for v in o: walk(v)
        elif isinstance(o, dict):
            for v in o.values(): walk(v)
    walk(d)
    return list(dict.fromkeys(found))

def plan(text):
    """把腳本拆成 [(聲音, 口音, 句子, 換人嗎)]"""
    rnd = random.Random(say_key(text))
    lines = []
    for ln in text.split('\n'):
        m = re.match(r'^\s*([WM]):\s*(.*)$', ln)
        t = (m.group(2) if m else ln).strip()
        if t: lines.append((m.group(1) if m else '', t))
    if any(w for w, _ in lines):
        f, mv, lang = rnd.choice(PAIRS)
        return [((mv if w == 'M' else f), lang, t) for w, t in lines]
    # 獨白：自我介紹的名字看得出男女就照著選
    m = re.search(r"(?:this is|my name is|I'm)\s+([A-Z][a-z]+)", text)
    name = m.group(1).lower() if m else ''
    pool = FEMALE if name in FEMALE_NAMES else MALE if name in MALE_NAMES else FEMALE + MALE
    v, lang = rnd.choice(pool)
    return [(v, lang, t) for _, t in lines]

def main():
    from kokoro_onnx import Kokoro
    k = Kokoro(os.path.join(MODEL, 'kokoro-v1.0.onnx'), os.path.join(MODEL, 'voices-v1.0.bin'))
    os.makedirs(OUT, exist_ok=True)
    scripts = collect()
    keep = set()
    made = 0
    for text in scripts:
        key = say_key(text)
        keep.add(key + '.mp3')
        dst = os.path.join(OUT, key + '.mp3')
        if os.path.exists(dst): continue
        sr = 24000
        parts = [np.zeros(int(sr * .35), dtype=np.float32)]
        prev = None
        for voice, lang, t in plan(text):
            if prev is not None:
                parts.append(np.zeros(int(sr * (.75 if voice != prev else .4)), dtype=np.float32))
            s, sr = k.create(t, voice=voice, speed=.95, lang=lang)
            parts.append(s.astype(np.float32))
            prev = voice
        parts.append(np.zeros(int(sr * .3), dtype=np.float32))
        wav = np.concatenate(parts)
        with tempfile.NamedTemporaryFile(suffix='.raw', delete=False) as fh:
            fh.write(wav.astype('<f4').tobytes())
        subprocess.run(['ffmpeg', '-v', 'error', '-y', '-f', 'f32le', '-ar', str(sr), '-ac', '1', '-i', fh.name,
                        '-af', 'loudnorm=I=-16:TP=-1.5', '-ar', '24000', '-c:a', 'libmp3lame', '-b:a', '48k', dst], check=True)
        os.unlink(fh.name)
        made += 1
        print(key, text[:60].replace('\n', ' / '))
    stale = [f for f in os.listdir(OUT) if f.endswith('.mp3') and f not in keep]
    for f in stale: os.unlink(os.path.join(OUT, f))
    print(f'腳本 {len(scripts)} 段：新做 {made} 個音檔，刪掉沒用到的 {len(stale)} 個')

if __name__ == '__main__':
    main()
