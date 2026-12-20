import json, sys
from tokenizers import Tokenizer
tok = Tokenizer.from_file(sys.argv[1])
texts = [
    "",
    "A cat walks on the grass, realistic style.",
    "A cinematic drone shot over a misty mountain lake at sunrise, golden light, 4k",
    "Text, watermarks, blurry image, JPEG artifacts",
    "  leading and   multiple    spaces  ",
    "tabs\tand\nnewlines\r\nhere",
    "一只猫在草地上散步，写实风格。",
    "東京の夜景、ネオンが輝く 🌃✨ cyberpunk",
    "Ünïcödé àccents — em dash … ellipsis “quotes” ‘single’",
    "emoji only 🦄🐉🔥💧 and ZWJ 👩‍👩‍👧",
    "numbers 1234567890 3.14159 -42 1e10 $99.99 50%",
    "URLs https://example.com/path?q=1&b=2 and email-like a.b@c.d",
    "<pad></s><unk> literal special tokens </s>",
    "<extra_id_0> sentinel <extra_id_99> tokens",
    "Привет мир! Γειά σου Κόσμε! مرحبا بالعالم שלום עולם",
    "हिन्दी पाठ और ภาษาไทย และ 한국어 텍스트",
    "rare glyphs: ꙮ 𓀀 𝔘𝔫𝔦𝔠𝔬𝔡𝔢 ﷽",
    "a" * 40 + " " + "b" * 17,
    "MixedCASE camelCaseWords snake_case_words kebab-case-words",
    "slow motion, close-up of a hummingbird drinking nectar; shallow depth of field (f/1.4), bokeh",
    " ".join(["word%d" % i for i in range(300)]),
]
out = [{"text": t, "ids": tok.encode(t).ids} for t in texts]
json.dump(out, open(sys.argv[2], "w"), ensure_ascii=False, indent=0)
print(len(out), "cases;", max(len(o["ids"]) for o in out), "max ids")
