"""Charts for the week replay. Run `forge test --match-contract WeekReplay` first, then:

    python3 demo/plot.py
"""

import csv
import os

import matplotlib

matplotlib.use("Agg")
import matplotlib.pyplot as plt  # noqa: E402

HERE = os.path.dirname(os.path.abspath(__file__))

SESSION_COLORS = {
    "REGULAR": None,
    "PRE": "#f3f0e6",
    "POST": "#f3f0e6",
    "OVERNIGHT": "#e6ebf3",
    "CLOSED": "#e9e9e9",
    "HALTED": "#f6d5d5",
}


def read(name):
    with open(os.path.join(HERE, name)) as f:
        return list(csv.DictReader(f))


def week_chart():
    rows = read("week-replay.csv")
    x = [int(r["step"]) for r in rows]
    price = [int(r["true_price"]) / 100 for r in rows]
    hodl = [int(r["hodl_value"]) for r in rows]
    passive = [int(r["passive_value"]) - h for r, h in zip(rows, hodl)]
    afterbell = [int(r["afterbell_value"]) - h for r, h in zip(rows, hodl)]

    fig, (ax1, ax2) = plt.subplots(2, 1, figsize=(12, 7), sharex=True, gridspec_kw={"height_ratios": [1, 1.3]})

    # Shade sessions.
    start = 0
    for i in range(1, len(rows) + 1):
        if i == len(rows) or rows[i]["session"] != rows[start]["session"]:
            color = SESSION_COLORS.get(rows[start]["session"])
            if color:
                for ax in (ax1, ax2):
                    ax.axvspan(x[start] - 0.5, x[i - 1] + 0.5, color=color, lw=0)
            start = i

    ax1.plot(x, price, color="#222", lw=1.4)
    ax1.set_ylim(min(price) * 0.98, max(price) * 1.02)
    ax1.set_ylabel("True price ($)")
    ax1.set_title("One simulated week: tokenized stock, passive LP vs Afterbell")

    ax2.axhline(0, color="#888", lw=0.8)
    ax2.plot(x, passive, label="Passive LP (0.30%, fixed range)", color="#c0392b", lw=1.6)
    ax2.plot(x, afterbell, label="Afterbell LP", color="#1f6f8b", lw=1.8)
    ax2.set_ylabel("LP value minus HODL ($)")
    ax2.legend(loc="upper left")

    # Day labels.
    ticks, labels = [], []
    for r in rows:
        if r["time"] == "12:00":
            ticks.append(int(r["step"]))
            labels.append(r["day"])
    ax2.set_xticks(ticks)
    ax2.set_xticklabels(labels)

    for label, color in [("Overnight", "#e6ebf3"), ("Pre/post", "#f3f0e6"), ("Closed", "#e9e9e9"), ("Halted", "#f6d5d5")]:
        ax1.bar(0, 0, color=color, label=label)
    ax1.legend(loc="upper left", fontsize=8, ncol=4)

    fig.tight_layout()
    fig.savefig(os.path.join(HERE, "week-replay.png"), dpi=150)


def montecarlo_chart():
    rows = read("montecarlo.csv")
    weeks = [int(r["week"]) for r in rows]
    edge = [int(r["afterbell_vs_hodl"]) - int(r["passive_vs_hodl"]) for r in rows]
    arb_p = [int(r["arb_passive"]) for r in rows]
    arb_a = [int(r["arb_afterbell"]) for r in rows]

    fig, (ax1, ax2) = plt.subplots(1, 2, figsize=(12, 4.2))
    ax1.bar(weeks, edge, color=["#1f6f8b" if e > 0 else "#c0392b" for e in edge])
    ax1.axhline(sum(edge) / len(edge), color="#222", lw=1, ls="--", label=f"average ${sum(edge) / len(edge):,.0f}")
    ax1.set_title("Afterbell LP minus passive LP, per week ($)")
    ax1.set_xlabel("Simulated week")
    ax1.legend()

    w = 0.4
    ax2.bar([i - w / 2 for i in weeks], arb_p, width=w, color="#c0392b", label="Passive")
    ax2.bar([i + w / 2 for i in weeks], arb_a, width=w, color="#1f6f8b", label="Afterbell")
    ax2.set_title("Lost to arbitrage, per week ($)")
    ax2.set_xlabel("Simulated week")
    ax2.legend()

    fig.suptitle("30 random weeks, fee-elastic order flow")
    fig.tight_layout()
    fig.savefig(os.path.join(HERE, "montecarlo.png"), dpi=150)


if __name__ == "__main__":
    week_chart()
    montecarlo_chart()
    print("wrote demo/week-replay.png and demo/montecarlo.png")
