# Builds sample/Bible.pdf from the public-domain Luther Bible of 1912.
#   curl -LO https://ebible.org/Scriptures/deu1912_vpl.zip && unzip deu1912_vpl.zip
#   python3 make-bible.py deu1912_vpl.txt Bible.tex && lualatex Bible.tex
import sys, re
src, out = sys.argv[1], sys.argv[2]
names = dict(zip("GEN EXO LEV NUM DEU JOS JDG RUT 1SA 2SA 1KI 2KI 1CH 2CH EZR NEH EST JOB PSA PRO ECC SOL ISA JER LAM EZE DAN HOS JOE AMO OBA JON MIC NAH HAB ZEP HAG ZEC MAL MAT MAR LUK JOH ACT ROM 1CO 2CO GAL EPH PHI COL 1TH 2TH 1TI 2TI TIT PHM HEB JAM 1PE 2PE 1JO 2JO 3JO JUD REV".split(), [
"1. Mose","2. Mose","3. Mose","4. Mose","5. Mose","Josua","Richter","Rut","1. Samuel","2. Samuel","1. Könige","2. Könige","1. Chronik","2. Chronik","Esra","Nehemia","Ester","Hiob","Psalmen","Sprüche","Prediger","Hoheslied","Jesaja","Jeremia","Klagelieder","Hesekiel","Daniel","Hosea","Joel","Amos","Obadja","Jona","Micha","Nahum","Habakuk","Zephanja","Haggai","Sacharja","Maleachi",
"Matthäus","Markus","Lukas","Johannes","Apostelgeschichte","Römer","1. Korinther","2. Korinther","Galater","Epheser","Philipper","Kolosser","1. Thessalonicher","2. Thessalonicher","1. Timotheus","2. Timotheus","Titus","Philemon","Hebräer","Jakobus","1. Petrus","2. Petrus","1. Johannes","2. Johannes","3. Johannes","Judas","Offenbarung"]))
esc = {"\\":r"\textbackslash{}","&":r"\&","%":r"\%","$":r"\$","#":r"\#","_":r"\_","{":r"\{","}":r"\}","~":r"\textasciitilde{}","^":r"\textasciicircum{}"}
def tex(s): return "".join(esc.get(c, c) for c in s)
o = open(out, "w")
o.write(r"""\documentclass[10pt,a4paper]{article}
\usepackage{fontspec}\usepackage[ngerman]{babel}\usepackage[margin=2cm]{geometry}
\setlength{\parindent}{0pt}\setlength{\parskip}{4pt}\pagestyle{plain}
\begin{document}
\begin{center}{\Huge Die Bibel}\\[1em]{\large nach der deutschen Übersetzung Martin Luthers, Fassung von 1912}\\[1em]
Gemeinfrei (public domain). Text: eBible.org, deu1912.\end{center}
\newpage
""")
book = chap = None; para = []
def flush():
    if para: o.write(" ".join(para) + "\n\n"); para.clear()
for line in open(src, encoding="utf-8"):
    m = re.match(r"(\S+) (\d+):(\d+) (.*)", line.rstrip("\n"))
    if not m: continue
    b, c, v, text = m.groups()
    if b != book:
        flush(); book, chap = b, None
        o.write("\\section*{%s}\n" % tex(names[b]))
    if c != chap:
        flush(); chap = c
        o.write("\\subsection*{%s. Kapitel}\n" % c)
    para.append("%s,%s %s" % (c, v, tex(text)))
    if len(para) >= 6: flush()
flush()
o.write("\\end{document}\n")
