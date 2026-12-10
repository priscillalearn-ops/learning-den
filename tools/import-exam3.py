# 把第三次段考的題本／講義／週作業本（Word 檔或 PDF）轉成題庫單元，加進 banks/sage.json。
#   b1（高一）：高一英文第三次段考複習題本 L7–L9 → B1L7／B1L8／B1L9＋模擬試題三回 B1EXAM3
#   b3（高二）：高二英文第三次段考講義（教師版）＋週作業本 L7–L9 → B3L7／B3L8／B3L9
#   sm1（高一三民乙版，PDF）：期末考複習題本＋週作業本＋講義學生版 U7–U8、R2–R3
#        → SM1U7／SM1U8／SM1R23＋模擬試題三回與週作業總複習 SM1EXAM3；講義的單字表另外出成中選英
# 用法：python3 tools/import-exam3.py b1|b3|sm1 [檔案資料夾，預設 ~/Downloads]
# 讀哪些檔案寫在下面的 SETS；Word 檔 Mac 用 textutil 轉文字，其他系統用 python-docx；PDF 用 pdftotext -layout。
# 收：詞彙選擇、中選英、英選中、文法選擇（原題四選一）；文意字彙、詞類變化改成四選一；
#     綜合測驗、文意選填取出題目那一句（其他空格填好答案）。
# 不收：閱讀測驗、篇章結構、混合題、翻譯、句型練習（要看整篇或要自己寫）。
# 改完要重跑 node tools/keys-sql.js，並給 Supabase 一份只含新單元的答案 SQL。
import json, os, random, re, shutil, subprocess, sys, tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
BANK = os.path.join(HERE, '..', 'banks', 'sage.json')
SET = sys.argv[1] if len(sys.argv) > 1 else 'b1'
SRC = os.path.expanduser(sys.argv[2] if len(sys.argv) > 2 else '~/Downloads')
CIRC = '①②③④⑤⑥⑦⑧⑨⑩'
ROMAN = {'I': 1, 'II': 2, 'III': 3, 'IV': 4, 'V': 5, 'VI': 6, 'VII': 7, 'VIII': 8, 'IX': 9, 'X': 10}
NUMS = '一二三四五六七八九十'

SETS = {
 'b1': {
  'grade': '高一',
  'docs': [('高一英文第三次段考複習題本_L7-L9.docx',
            {'L7': 'B1L7', 'L8': 'B1L8', 'L9': 'B1L9', 'M1': 'B1EXAM3', 'M2': 'B1EXAM3', 'M3': 'B1EXAM3'}, 'h1')],
  'units': [
   ('B1L7', '龍騰', '龍騰 B1 L7　From Trash to Triumph', 'B1 L7', '疑問詞 + to + VR、使役動詞 have + O + p.p.／VR'),
   ('B1L8', '龍騰', '龍騰 B1 L8　Convenience Stores', 'B1 L8', 'so that + S + can/will + VR、the + 比較級..., the + 比較級...'),
   ('B1L9', '龍騰', '龍騰 B1 L9　Fighting for or against Graffiti', 'B1 L9', 'while／whereas 表對比、分詞構句'),
   ('B1EXAM3', '龍騰', '龍騰 B1 第三次段考模擬試題（L7–L9，三回）', '高一三段模擬', 'L7–L9 綜合'),
  ],
  'presets': [('龍騰高一第三次段考（L7–L9）', ['B1L7', 'B1L8', 'B1L9', 'B1EXAM3'], '龍騰高一第二次段考（L4–L6）')],
  'after': {'B1L7': 'B1L6', 'B1L8': 'B1L7', 'B1L9': 'B1L8', 'B1EXAM3': 'B1L9'}},
 'b3': {
  'grade': '高二',
  'docs': [('高二英文第三次段考講義_L7-L9_教師版.docx', {'L7': 'B3L7', 'L8': 'B3L8', 'L9': 'B3L9'}, 'h2'),
           ('高二英文第三次段考_週作業本_L7-L9.docx',
            {'W1': 'B3L7', 'W2': 'B3L7', 'W3': 'B3L8', 'W4': 'B3L8', 'W5': 'B3L9', 'W6': 'B3L9'}, 'h2')],
  'units': [
   ('B3L7', '龍騰', '龍騰 B3 L7　Bodies Speak Louder Than Words', 'B3 L7', 'the belief/news/fact + that 同位語、can’t help but + VR／can’t help + V-ing'),
   ('B3L8', '龍騰', '龍騰 B3 L8　Elephant Abuse: The Thai Tourism Industry’s Dark Secret', 'B3 L8', 'N, all/most/some... of which/whom、It is (high) time that + S + 過去式'),
   ('B3L9', '龍騰', '龍騰 B3 L9　Mazu Mania: A Great Pilgrimage That Unifies the People', 'B3 L9', '否定副詞倒裝 Never/Seldom/Hardly...、It is no exaggeration to say that...'),
  ],
  'presets': [('龍騰高二第三次段考（L7–L9）', ['B3L7', 'B3L8', 'B3L9'], '龍騰高二第二次段考（L4–L6）')],
  'after': {'B3L7': 'B3L6', 'B3L8': 'B3L7', 'B3L9': 'B3L8'}},
 'sm1': {
  'grade': '高一',
  'docs': [('高一英文三民期末考複習題本_U7-U8_R2-R3.pdf',
            {'U7': 'SM1U7', 'U8': 'SM1U8', 'R23': 'SM1R23', 'M1': 'SM1EXAM3', 'M2': 'SM1EXAM3', 'M3': 'SM1EXAM3'}, 'sm'),
           ('高一英文三民期末考_週作業本_U7-U8_R2-R3.pdf',
            {'W1': 'SM1U7', 'W2': 'SM1U7', 'W3': 'SM1U8', 'W4': 'SM1U8', 'W5': 'SM1R23', 'W6': 'SM1EXAM3'}, 'sm'),
           ('高一英文三民期末考講義_U7-U8_R2-R3_學生版.pdf',
            {'U7': 'SM1U7', 'U8': 'SM1U8', 'R2': 'SM1R23', 'R3': 'SM1R23'}, 'sm')],
  'wordlist': ('高一英文三民期末考講義_U7-U8_R2-R3_學生版.pdf', {'U7': 'SM1U7', 'U8': 'SM1U8', 'R2': 'SM1R23', 'R3': 'SM1R23'}),
  'units': [
   ('SM1U7', '三民乙版', '三民乙版 B1 U7　A Christmas Carol', 'B1 U7', '過去完成式 had + p.p.、be about to VR... when、urge + O + to VR、Instead'),
   ('SM1U8', '三民乙版', '三民乙版 B1 U8　Brew a Better Life for Coffee Farmers', 'B1 U8', '比較級（much/far + 比較級）、By + V-ing、in the long run／to date'),
   ('SM1R23', '三民乙版', '三民乙版 B1 Review 2–3　The Chinese Marie Curie／Our Green Actions', 'B1 R2–3', 'not always 部分否定、現在完成（進行）式、regardless of'),
   ('SM1EXAM3', '三民乙版', '三民乙版 B1 期末考模擬試題（U7–U8、R2–R3，三回＋總複習）', '三民高一期末模擬', 'U7–U8、R2–R3 綜合'),
  ],
  'presets': [('三民乙版高一第三次段考（U7–U8、R2–R3）', ['SM1U7', 'SM1U8', 'SM1R23', 'SM1EXAM3'], '三民乙版 B1 U4–U6（第二次段考）')],
  'after': {'SM1U7': 'SM1U6', 'SM1U8': 'SM1U7', 'SM1R23': 'SM1U8', 'SM1EXAM3': 'SM1R23'}}}
CFG = SETS[SET]

# ---------- 讀 Word ----------
ROMAN_RE = r'(?:VIII|VII|VI|IV|IX|III|II|I|V|X)'
SEC_HEAD = re.compile(r'^((?:[一二三四五六七八九十]+、|' + ROMAN_RE + r'\.\s+)[^\d(（]*(?:[（(][^）)]*[一-鿿][^）)]*[）)])?)\s*(.*)$')

def norm_pdf(txt):
    """pdftotext -layout 的文字整理成跟 Word 轉出來差不多：去頁首頁碼、中文字間的空白，
    解答區每個大題併成一行（PDF 的答案會跨行斷開）"""
    out = []
    for l in txt.replace('\f', '\n').split('\n'):
        if re.fullmatch(r'\s*(Priscilla|\d+)\s*', l): continue
        l = re.sub(r'\s*發下日期.*$', '', l)
        l = re.sub(r'(?<=[一-鿿、（）])[ ]+(?=[一-鿿、（）])', '', l)
        l = re.sub(r'文法選擇\s*[（(]([^）)]*)[）)]',  # 同一課有兩個「文法選擇」大題；配分說明拿掉
                   lambda m: '文法選擇' + ('' if '分' in m.group(1) else '・' + re.sub(r'[\d\s]', '', m.group(1))), l)
        if out and re.search(r'\([A-J]\)$', out[-1]) and l.strip():  # 選項代號和選項被斷在兩行
            out[-1] += ' ' + l.strip(); continue
        out.append(l.rstrip())
    cut = max(i for i, l in enumerate(out) if l.strip() in ('解答', '解答（簡答）'))
    ans, buf = [], None
    def flush():
        if buf is not None:
            j = ' '.join(buf)
            j = re.sub(r'(?<=\S)\s+\d+\.\s*(?=\(1\)|①)', ' ／', j)  # 多篇綜合測驗／文意選填：1. (1)C … 2. (1)D
            ans.append(re.sub(r'\(s\)', '', j))
    for l in out[cut + 1:]:
        s_ = l.strip()
        if not s_: continue
        if unit_key(s_):
            flush(); buf = None; ans.append(s_); continue
        if re.match(r'^(Grammar|Practice|VOC Practice)', s_):
            flush(); buf = None; ans.append('十、其他'); continue
        m = SEC_HEAD.match(s_)
        if m and sec_name(m.group(1)):
            flush(); ans.append(m.group(1)); buf = [m.group(2)] if m.group(2) else []; continue
        if buf is not None: buf.append(s_)
    flush()
    return '\n'.join(out[:cut + 1] + ans)

def text_of(name):
    p = os.path.join(SRC, name)
    if name.endswith('.pdf'):
        r = subprocess.run(['pdftotext', '-layout', p, '-'], check=True, capture_output=True)
        return norm_pdf(r.stdout.decode('utf-8'))
    if shutil.which('textutil'):
        with tempfile.TemporaryDirectory() as d:
            out = os.path.join(d, 'x.txt')
            subprocess.run(['textutil', '-convert', 'txt', '-output', out, p], check=True)
            return open(out, encoding='utf-8').read()
    import docx
    from docx.table import Table
    from docx.text.paragraph import Paragraph
    out = []
    def walk(parent, body):
        for ch in body.iterchildren():
            tag = ch.tag.split('}')[1]
            if tag == 'p': out.append(Paragraph(ch, parent).text)
            elif tag == 'tbl':
                for row in Table(ch, parent).rows:
                    seen = []
                    for c in row.cells:
                        if c._tc in seen: continue
                        seen.append(c._tc); walk(c, c._tc)
    d = docx.Document(p); walk(d, d.element.body)
    return '\n'.join(out)

# ---------- 共用 ----------
def clean(s): return re.sub(r'\s+', ' ', s).strip()

def nostar(s): return re.sub(r'(?<=[A-Za-z])\*', '', s)  # 文章裡的註解記號 horizon*

def opts4(s):
    m = re.search(r'\(A\)\s*(.*?)\s*\(B\)\s*(.*?)\s*\(C\)\s*(.*?)\s*\(D\)\s*(.*?)\s*$', s, re.S)
    return [clean(x) for x in m.groups()] if m else None

def blank(s): return re.sub(r'_{3,}', '____', s)

def fill(stem, ans):
    if '____' not in stem: return None
    out = stem
    for p in [a.strip() for a in ans.split(';')]: out = out.replace('____', '' if p == '×' else p, 1)
    return re.sub(r'\s+([,.?!])', r'\1', re.sub(r'\s{2,}', ' ', out)).strip()

def sentences(p):
    return [x for part in re.split(r'\s*‧\s*', p)  # 條列（‧Day 1: …）每條自己一句
            for x in re.split(r'(?<!\bMr\.)(?<!\bMs\.)(?<!\bDr\.)(?<!\bMrs\.)(?<=[.!?”"])\s+(?=[A-Z“"(　①-⑩])', part) if x.strip()]

def is_zh(s): return bool(re.search(r'[一-鿿]', s))

def unit_key(line):
    s = line.strip()
    m = re.match(r'^(?:\S*英文[　 ]+)?(Lesson|Week|Quiz)\s*(\d+)(?:\s*[　（(]|$)', s)
    if m: return {'Lesson': 'L', 'Week': 'W', 'Quiz': 'Q'}[m.group(1)] + m.group(2)
    m = re.match(r'^第([一二三四五六七八九十])回$', s)
    if m: return 'W%d' % (NUMS.index(m.group(1)) + 1)
    m = re.match(r'^Unit\s*(\d+)(?!\s*[～~–-])\b', s)
    if m: return 'U' + m.group(1)
    m = re.match(r'^Review\s*(\d)\s*[–-]\s*(\d)\b', s)
    if m: return 'R' + m.group(1) + m.group(2)
    m = re.match(r'^Review\s*(\d)(?!\s*[～~–-])\b', s)
    if m: return 'R' + m.group(1)
    m = re.match(r'^(?:第三次段考|期末考)模擬試題\s*第([一二三])回', s)
    if m: return 'M%d' % (NUMS.index(m.group(1)) + 1)
    return None

def sec_name(line):
    s = line.strip()
    m = re.match(r'^(?:[一二三四五六七八九十]+、|(?:I|II|III|IV|V|VI|VII|VIII|IX|X)\.\s+)(.+)$', s)
    if not m: return None
    name = m.group(1)
    rest = ''
    m2 = re.match(r'^([^（(　]+?)\s*(?:[（(][^）)]*[）)])?\s*(?:　(.*))?$', name)
    if m2: name, rest = m2.group(1).strip(), (m2.group(2) or '')
    return name, rest

def split_doc(txt):
    """回傳 (題目區, 答案區)，各自是 {(單元, 大題名稱): [行]}；答案和大題同一行的，放在第一行"""
    lines = [l.rstrip() for l in txt.split('\n')]
    cut = max(i for i, l in enumerate(lines) if l.strip() in ('解答', '解答（簡答）', 'Answer', '簡答'))
    def group(ls):
        out, u, sec = {}, None, None
        for l in ls:
            k = unit_key(l)
            if k: u, sec = k, None; continue
            sn = sec_name(l)
            if sn and u:
                sec = sn[0]; out.setdefault((u, sec), [])
                if sn[1]: out[(u, sec)].append(sn[1])
                continue
            if u and sec is not None: out[(u, sec)].append(l)
        return out
    return group(lines[:cut]), group(lines[cut + 1:])

def mc_items(ls):
    """選擇題：'1. （　　）stem (A)…' 一行，或 '（　）\t1.\tstem' 下一行接選項。回傳 [(題號, 題幹, 選項)]"""
    items, cur = [], None
    for l in ls:
        s = l.strip()
        m = re.match(r'^(\d+)\.\s*（\s*）\s*(.*)$', s) or re.match(r'^（\s*）\s*(\d+)\.\s*(.*)$', s)
        if m:
            if cur: items.append(cur)
            cur = [int(m.group(1)), m.group(2)]
        elif cur and re.match(r'^\([A-D]\)', s):
            cur[1] += ' ' + s
        elif cur and s and ('(A)' not in cur[1] or not re.search(r'\(D\)\s*\S', cur[1])):  # 題幹或選項換行
            cur[1] += ' ' + s  # 題幹換行
        elif s:
            if cur: items.append(cur); cur = None
    if cur: items.append(cur)
    out = []
    for n, rest in items:
        i = rest.find('(A)')
        if i < 0: continue
        o = opts4(rest[i:])
        if o: out.append((n, clean(rest[:i]), o))
    return out

def mc_keys(ls):
    return {int(n): a for n, a in re.findall(r'(\d+)\.\s*([A-D])\b', ' '.join(ls))}

def keyed_words(ls):
    """填空答案：'1. sensitive　2. exposure'"""
    out = {}
    for l in ls:
        t = l.strip()
        if not t: continue
        if not re.match(r'^\d+\.', t): break
        for n, w in re.findall(r'(\d+)\.\s*([^　\t]+?)\s*(?=\d+\.|$)', t): out.setdefault(int(n), w.strip())
    return out

def keyed_items(ls):
    out = {}
    for l in ls:
        s = re.sub(r'^_{3,}\s*', '', l.strip())
        m = re.match(r'^(\d+)\.\s*(.*)$', s)
        if m and '___' in m.group(2): out.setdefault(int(m.group(1)), m.group(2).strip())
    return out

def answer_groups(ls):
    """綜合測驗／文意選填答案：每篇一組。'1. (1)B (2)D'、'(1) A (2) C／第二篇：(1) D'、'1. ①B ②E'、'1.D 2.I／第二篇：1.D'"""
    res = []
    for l in ls:
        for part in re.split(r'／', l):
            a = re.findall(r'\((\d+)\)\s*([A-J])\b', part)
            b = re.findall(r'([①-⑩])\s*([A-J])\b', part)
            c = re.findall(r'(?<![\d(])(\d+)\.\s*([A-J])\b', part)
            if a: res.append({int(n): x for n, x in a})
            elif b: res.append({CIRC.index(ch) + 1: x for ch, x in b})
            elif c: res.append({int(n): x for n, x in c})
    return res


def blank_re(n):
    return r'\s*(?:\(%d\)|%s)\s*' % (n, CIRC[n - 1])

def cloze_passages(ls):
    """回傳 [(文章, {題號: 選項})]；題目行 '（　）(1) (A)…'，選項可能換到下一行"""
    out, text, qs, last = [], [], {}, None
    for l in ls:
        s = l.strip()
        if not s: continue
        m = re.match(r'^（\s*）\s*\((\d+)\)\s*(.*)$', s)
        if m:
            last = int(m.group(1)); qs[last] = m.group(2); continue
        if last is not None and re.match(r'^\([B-D]\)', s) and '(D)' not in qs[last]:
            qs[last] += ' ' + s; continue
        if s.startswith('※') or re.match(r'^\d+\.\s*作答', s):
            if qs: out.append((' '.join(text), qs)); text, qs, last = [], {}, None
            continue
        if qs:
            out.append((' '.join(text), qs)); text, qs, last = [], {}, None
        if s.startswith('註') or s.startswith('作答'): continue
        text.append(nostar(re.sub(r'^\d+\.\s*', '', s)))
    if qs: out.append((' '.join(text), qs))
    return [(t, {n: opts4(v) for n, v in q.items() if opts4(v)}) for t, q in out]

def one_blank(s, n, fills, mark):
    """把第 n 格換成 ____，同句其他格填好答案"""
    nums = [int(x) for x in re.findall(r'\((\d+)\)', s)] + [CIRC.index(c) + 1 for c in re.findall(r'[①-⑩]', s)]
    stem = s
    for m in dict.fromkeys(nums):
        if m != n and fills.get(m): stem = re.sub(blank_re(m), ' ' + fills[m].replace('×', '').split(';')[0].strip() + ' ', stem)
    stem = re.sub(blank_re(n), ' ____ ', stem)
    return re.sub(r'\s{2,}', ' ', stem).replace(' ,', ',').replace(' .', '.').strip()

def cloze(ls, keys, tag):
    out = []
    for (text, qs), key in zip(cloze_passages(ls), keys):
        tn = sorted({int(x) for x in re.findall(r'\((\d+)\)', text)})
        if tn and not set(tn) & set(qs) and len(tn) == len(qs):  # 文章空格 (6)–(10)，題目卻是 (1)–(5)
            mp = dict(zip(tn, sorted(qs)))
            text = re.sub(r'\((\d+)\)', lambda m: '(%d)' % mp.get(int(m.group(1)), int(m.group(1))), text)
        ans = {n: qs[n]['ABCD'.index(key[n])] for n in qs if key.get(n, 'X') in 'ABCD'}
        for s in sentences(text):
            for n in dict.fromkeys(int(x) for x in re.findall(r'\((\d+)\)', s)):
                if n not in ans: continue
                stem = one_blank(s, n, ans, '')
                full = fill(stem, ans[n])
                out.append([f'【{tag}綜合測驗】{stem}', qs[n], 'ABCD'.index(key[n]), f'完整句：{full}' if full else ''])
    return out

def fill_bank(ls, keys, tag, rnd):
    """文意選填：選項庫 (A)…(J)，文章裡 (1)… 或 ①…"""
    blocks, cur, text = [], None, []
    pat = r'\(([A-J])\)\s*([^()（\t　]+(?:[ ][^()（\t　]+)*?)\s*(?=\([A-J]\)|$)'
    for l in ls:
        s = l.strip()
        if not s or s.startswith('作答') or s.startswith('註') or s.startswith('※') or re.match(r'^\d+\.\s*作答', s): continue
        if re.match(r'^([①-⑩]|\d+\.\s*)_', s) or re.match(r'^[①-⑩]\s*_', s): continue
        if re.match(r'^(\d+\.\s*)?\(A\)', s):
            if cur and text: blocks.append((cur, ' '.join(text)))
            cur, text = dict(re.findall(pat, re.sub(r'^\d+\.\s*', '', s))), []
            continue
        if cur is not None and re.match(r'^\([F-J]\)', s) and not text:
            cur.update(re.findall(pat, s)); continue
        if cur is not None: text.append(nostar(s))
    if cur and text: blocks.append((cur, ' '.join(text)))
    out = []
    for (bank, text), key in zip(blocks, keys):
        bank = {k: clean(v) for k, v in bank.items()}
        ans = {n: bank.get(x) for n, x in key.items()}
        for s in sentences(text):
            nums = [int(x) for x in re.findall(r'\((\d+)\)', s)] + [CIRC.index(c) + 1 for c in re.findall(r'[①-⑩]', s)]
            for n in dict.fromkeys(nums):
                if not ans.get(n): continue
                stem = one_blank(s, n, ans, '')
                others = [v for v in bank.values() if v != ans[n]]
                rnd.shuffle(others)
                o = others[:3] + [ans[n]]; rnd.shuffle(o)
                if stem.startswith('____'): o = [x[0].upper() + x[1:] for x in o]  # 句首的空格：選項大寫開頭
                a = next(i for i, x in enumerate(o) if x.lower() == ans[n].lower())
                out.append([f'【{tag}文意選填】{stem}', o, a, f'完整句：{fill(stem, o[a])}'])
    return out

def glossary(txt):
    g = {}
    for l in txt.split('\n'):
        m = re.match(r'^\s*(?:\d+\.\s+)?([A-Za-z][A-Za-z \-’\'.]*?)\s*(?:\[[^\]]*\])?\s+((?:n|v|vt|vi|adj|adv|prep|conj|phr|pron)\.[^一-鿿]{0,20}?)\s*([一-鿿（][^　]*)', l)
        if m and len(m.group(1)) <= 30:
            w = m.group(1).strip().lower()
            pos = re.sub(r'\s+', ' ', m.group(2)).strip()
            zh = re.split(r'\s{2,}|　|：|\s(?=[A-Za-z])', m.group(3))[0].strip()  # 講義的英英解釋不要
            if w not in g: g[w] = f'{m.group(1).strip()} ({pos}) {zh}'
    return g

def gloss_for(g, w):
    w = w.lower().strip()
    if w in g: return g[w]
    for cut in (1, 2, 3, 4):
        if len(w) - cut >= 4:
            for k in g:
                if k.startswith(w[:-cut]) and abs(len(k) - len(w)) <= 3: return g[k]
    return ''

def word_choice(stem, a, pool, rnd, family=None):
    """填空題改四選一：同字族（有提示字時）或字尾相同的字當錯的選項"""
    alts = {x.strip().lower() for x in a.split('/')}; a = a.split('/')[0].strip()
    al = a.lower()
    cands = []
    if family:
        cands = [w for w in pool if w not in alts and w[:4] == family[:4]]
        if family not in alts: cands = [family] + cands
        cands = list(dict.fromkeys(cands))
    if len(cands) < 3:
        suf = lambda w: w[-2:] if len(w) > 3 else w
        more = [w for w in pool if w not in alts and w not in cands and suf(w) == suf(al)]
        rnd.shuffle(more); cands += more
    if len(cands) < 3:
        more = [w for w in pool if w not in alts and w not in cands]
        rnd.shuffle(more); cands += more
    if len(cands) < 3: return None
    head = cands[:3] if not family else (cands[:1] + rnd.sample(cands[1:], min(2, len(cands) - 1)))[:3]
    o = head + [al]; rnd.shuffle(o)
    if a[0].isupper(): o = [x[0].upper() + x[1:] for x in o]
    if len(set(x.lower() for x in o)) < 4: return None
    return o, o.index(a if a[0].isupper() else al)

POS = r'(?:n|v|vt|vi|adj|adv|prep|conj|phr|pron)\.'

def word_list(txt, umap):
    """講義的單字表（Words for Production／Recognition、Phrases、Vocabulary Bank）→ {單元: [(英文, 詞性, 中文)]}"""
    out, u, on = {}, None, False
    for l in txt.split('\n'):
        s = l.strip()
        k = unit_key(s)
        if k: u = k; continue
        if re.match(r'^(Vocabulary|Words for|Phrases)', s): on = True; continue
        if re.match(r'^(VOC Practice|Practice|Reading Selection)', s): on = False; continue
        if not on or umap.get(u) is None: continue
        m = re.match(r'^\d+\.\s+([a-z][A-Za-z \-’\'/.]*?)\s*(?:\[[^\]]*\]\s*)?((?:' + POS + r'[ ;,]*(?:sing\.|pl\.|\[[CU]\])*[ ;,]*)*)\s*(?:\([^)]*\)\s*)?(?:\[[CU]\]\s*)*([一-鿿（《][^A-Za-z]*)', s)
        if not m: continue
        en, pos = m.group(1).strip(' .'), re.sub(r'\s+', ' ', m.group(2)).strip(' ;,')
        zh = re.sub(r'\s+', '', m.group(3)).strip('，,；;：:').rstrip('（')
        zh = '；'.join(zh.split('；')[:2])
        if not zh or len(en) > 40: continue
        pos = pos or ('phr.' if ' ' in en else '')
        out.setdefault(umap[u], [])
        if en.lower() not in [x[0].lower() for x in out[umap[u]]]: out[umap[u]].append((en, pos, zh))
    return out

def list_questions(words, rnd):
    qs = []
    for en, pos, zh in words:
        same = [w[0] for w in words if w[0] != en and ((' ' in w[0]) == (' ' in en))]
        if len(same) < 3: same = [w[0] for w in words if w[0] != en]
        if len(same) < 3: continue
        o = rnd.sample(same, 3) + [en]; rnd.shuffle(o)
        qs.append([f'「{zh}」的英文是？', o, o.index(en), f'{en} ({pos}) {zh}' if pos else f'{en} {zh}'])
    return qs

# ---------- 主流程 ----------
VOCAB_MC = ('中選英', '英選中', '單字選擇', '詞彙題', '詞彙選擇', '詞彙複習')

def build():
    rnd = random.Random(20261207)
    units = {u[0]: {'v': [], 'g': [], 'c': []} for u in CFG['units']}
    texts = [(name, umap, text_of(name)) for name, umap, _ in CFG['docs']]
    g = {}
    for _, _, txt in texts:
        for k, v in glossary(txt).items(): g.setdefault(k, v)
    for name, umap, txt in texts:
        Q, A = split_doc(txt)
        # 所有填空答案當單字池（錯的選項從這裡挑）
        pool = sorted({w.lower() for (u, sec), ls in A.items() if sec in ('文意字彙', '詞類變化')
                       for v in keyed_words(ls).values() for w in v.split('/') if re.fullmatch(r'[A-Za-z]+', w.strip())}
                      | {w for w in g if re.fullmatch(r'[a-z]+', w)})
        pool = [w.strip() for w in pool]
        for (u, sec), ls in Q.items():
            uid = umap.get(u)
            if not uid: continue
            key = A.get((u, sec), [])
            lab = {'W': '第%s回 ', 'M': '模擬第%s回 '}.get(u[0], '%s')
            lab = lab % NUMS[int(u[1:]) - 1] if u[0] in 'WM' else ''
            tag = lab + ('週作業・' if '週作業' in name else '')
            if sec in VOCAB_MC or sec.startswith('文法選擇') or sec == '文法複習':
                ks = mc_keys(key)
                for n, stem, o in mc_items(ls):
                    if n not in ks: continue
                    a = 'ABCD'.index(ks[n]); stem = blank(stem)
                    if sec.startswith('文法'):
                        full = fill(stem, o[a])
                        units[uid]['g'].append([f'【{tag}文法】{stem}', o, a, f'完整句：{full}' if full else ''])
                    elif '____' not in stem and is_zh(stem) and not is_zh(o[a]):
                        units[uid]['v'].append([f'「{stem}」的英文是？', o, a, gloss_for(g, o[a]) or f'{o[a]} {stem}'])
                    elif '____' not in stem and not is_zh(stem) and is_zh(o[a]):
                        units[uid]['v'].append([f'「{stem}」是什麼意思？', o, a, gloss_for(g, stem) or f'{stem} {o[a]}'])
                    else:
                        full = fill(stem, o[a])
                        units[uid]['v'].append([f'【{tag}單字】{stem}', o, a, gloss_for(g, o[a]) or (f'完整句：{full}' if full else '')])
            elif sec in ('文意字彙', '單字拼寫', '詞類變化'):
                kw, it = keyed_words(key), keyed_items(ls)
                for n in kw:
                    if n not in it: continue
                    stem, a = it[n], kw[n]
                    m = re.search(r'_{3,}\s*\(([A-Za-z]+)\)', stem)
                    if m:  # 詞類變化：____ (exhibit)
                        r = word_choice(stem, a, pool, rnd, family=m.group(1).lower())
                        s2 = stem[:m.start()] + f'____ ({m.group(1)})' + stem[m.end():]
                        kind = '詞類變化'
                    else:  # 首字母提示：p______l
                        hint = re.search(r'([A-Za-z]*)_{3,}([A-Za-z]*)', stem)
                        if not hint: continue
                        r = word_choice(stem, a, pool, rnd)
                        s2 = stem[:hint.start()] + '____' + stem[hint.end():]
                        kind = '文意字彙'
                    if not r: continue
                    o, ai = r
                    first = a.split('/')[0].strip()
                    ex = gloss_for(g, first)
                    ex = (f'答案：{first}' + (f'（首字母 {first[0]}）' if kind == '文意字彙' else '')) + (f'｜{ex}' if ex else '')
                    units[uid]['v'].append([f'【{tag}{kind}】{s2}', o, ai, ex])
            elif sec == '綜合測驗':
                units[uid]['c'] += cloze(ls, answer_groups(key), tag)
            elif sec == '文意選填':
                units[uid]['c'] += fill_bank(ls, answer_groups(key), tag, rnd)
    if 'wordlist' in CFG:
        name, umap = CFG['wordlist']
        txt = next(t for n, _, t in texts if n == name)
        for uid, ws in word_list(txt, umap).items():
            print(uid, '單字表', len(ws), '個')
            units[uid]['v'] = list_questions(ws, rnd) + units[uid]['v']
    return units

def main():
    units = build()
    d = json.load(open(BANK, encoding='utf-8'))
    meta = {u[0]: u for u in CFG['units']}
    d['units'] = [u for u in d['units'] if u['id'] not in meta]
    for uid, (_, pub, name, short, gram) in meta.items():
        q = units[uid]
        for t in 'vgc':  # 去掉重複題、選項不足四個的題
            seen, keep = set(), []
            for x in q[t]:
                k = (x[0], tuple(x[1]))
                if k not in seen and len(set(x[1])) == 4 and all(x[1]): seen.add(k); keep.append(x)
            q[t] = keep
        unit = {'id': uid, 'pub': pub, 'grade': CFG['grade'], 'name': name, 'short': short,
                'src': {'v': f'{short} 單字・片語', 'g': f'{short} 文法：{gram}', 'c': f'{short} 綜合測驗・文意選填'}, **q}
        after = CFG['after'][uid]
        i = next(i for i, u in enumerate(d['units']) if u['id'] == after)
        d['units'].insert(i + 1, unit)
        print(uid, {t: len(q[t]) for t in 'vgc'})
    for name, ids, after in CFG['presets']:
        d['presets'] = [p for p in d['presets'] if p['name'] != name]
        i = next(i for i, p in enumerate(d['presets']) if p['name'] == after)
        d['presets'].insert(i + 1, {'name': name, 'ids': ids})
    json.dump(d, open(BANK, 'w', encoding='utf-8'), ensure_ascii=False, separators=(',', ':'))

if __name__ == '__main__':
    main()
