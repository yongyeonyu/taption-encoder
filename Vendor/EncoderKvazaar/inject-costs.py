"""Insert arm64 paths only into the temporary, hash-checked Kvazaar source."""
from pathlib import Path
import sys

source = Path(sys.argv[1])
text = source.read_text()
reference = ["#include <stdint.h>", "typedef uint8_t kvz_pixel;", "#define KVZ_BIT_DEPTH 8"]
calls = {
    "reg_sad_generic": "encoder_sad(data1, data2, width, height, stride1, stride2)",
    "pixels_calc_ssd_generic": "encoder_ssd(ref, rec, ref_stride, rec_stride, width)",
    "satd_8x8_subblock_generic": "encoder_satd8(piOrg, iStrideOrg, piCur, iStrideCur)",
}
for name, call in calls.items():
    marker = "static unsigned " + name + "("
    if text.count(marker) != 1:
        raise RuntimeError(f"Unexpected Kvazaar implementation of {name}")
    start = text.index(marker)
    body = text.index("\n{\n", start) + 3
    end = text.index("\n}\n", body)
    reference.append(text[start:end+2])
    text = (text[:body] + "#if defined(__aarch64__) && KVZ_BIT_DEPTH == 8\n"
            + f"  return {call};\n#else\n" + text[body:end] + "\n#endif" + text[end:])

source.write_text('#if defined(__aarch64__)\n#include "arm-costs.h"\n#endif\n' + text)
Path("cost-reference.h").write_text("\n".join(reference) + "\n")
