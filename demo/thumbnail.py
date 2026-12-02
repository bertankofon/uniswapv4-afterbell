"""Project thumbnail for the submission form: python3 demo/thumbnail.py -> demo/thumbnail.png"""

import csv
import os

import matplotlib

matplotlib.use("Agg")
import matplotlib.pyplot as plt  # noqa: E402

HERE = os.path.dirname(os.path.abspath(__file__))
rows = list(csv.DictReader(open(os.path.join(HERE, "week-replay.csv"))))
x = [int(r["step"]) for r in rows]
hodl = [int(r["hodl_value"]) for r in rows]
passive = [int(r["passive_value"]) - h for r, h in zip(rows, hodl)]
afterbell = [int(r["afterbell_value"]) - h for r, h in zip(rows, hodl)]

fig = plt.figure(figsize=(12, 6.3), dpi=100)
fig.patch.set_facecolor("#14181c")
fig.text(0.06, 0.80, "Afterbell", color="white", fontsize=54, fontweight="bold")
fig.text(0.06, 0.70, "Session-aware, curator-managed liquidity", color="#cfd8dc", fontsize=22)
fig.text(0.06, 0.645, "for tokenized-stock pools on Uniswap v4", color="#cfd8dc", fontsize=22)
fig.text(
    0.06,
    0.54,
    "regular · after-hours · overnight · weekend · halt · reopen",
    color="#7fb3c8",
    fontsize=16,
)

ax = fig.add_axes([0.06, 0.08, 0.88, 0.38])
ax.set_facecolor("#14181c")
for s in ax.spines.values():
    s.set_visible(False)
ax.tick_params(colors="#14181c")
ax.set_xticks([])
ax.set_yticks([])
ax.axhline(0, color="#455a64", lw=1)
ax.plot(x, passive, color="#e57373", lw=2.4, label="passive LP")
ax.plot(x, afterbell, color="#4fc3f7", lw=2.8, label="Afterbell LP")
ax.legend(loc="lower left", frameon=False, labelcolor="#cfd8dc", fontsize=14)
fig.text(0.94, 0.47, "LP value vs HODL, one simulated week", color="#78909c", fontsize=12, ha="right")

fig.savefig(os.path.join(HERE, "thumbnail.png"), facecolor=fig.get_facecolor())
print("wrote demo/thumbnail.png")
