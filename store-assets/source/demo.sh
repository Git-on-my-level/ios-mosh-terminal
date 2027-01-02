set -e
cat > /home/dev/.bashrc <<'B'
export LANG=C.UTF-8 LC_ALL=C.UTF-8 EDITOR=vim
PS1="\[\e[1;32m\]dev@studio\[\e[0m\] \[\e[1;34m\]\w\[\e[0m\] \$ "
alias ls='ls --color=auto'
B
cp /home/dev/.bashrc /home/dev/.bash_profile
cat > /home/dev/.tmux.conf <<'B'
set -g default-terminal "screen-256color"
set -g status-style "bg=colour236,fg=colour250"
set -g status-left " #S "
set -g status-left-length 20
set -g status-right "#h "
set -g window-status-current-style "fg=colour114,bold"
B
mkdir -p /home/dev/forecast/tests; cd /home/dev/forecast
cat > forecast.py <<'B'
"""Turn hourly readings into a daily forecast."""
from dataclasses import dataclass
from statistics import mean


@dataclass(frozen=True)
class Reading:
    hour: int
    celsius: float
    rain_mm: float = 0.0


def daily(readings: list[Reading]) -> dict:
    """High, low, mean and total rain for a day."""
    if not readings:
        raise ValueError("no readings")
    temps = [r.celsius for r in readings]
    return {
        "high": max(temps),
        "low": min(temps),
        "mean": round(mean(temps), 1),
        "rain_mm": round(sum(r.rain_mm for r in readings), 1),
    }


def trend(days: list[dict]) -> str:
    """Compare the last day with the week before it."""
    *week, today = days
    change = today["mean"] - mean(d["mean"] for d in week)
    if abs(change) < 1:
        return "steady"
    return "warmer" if change > 0 else "colder"
B
cat > tests/test_forecast.py <<'B'
import unittest
from forecast import Reading, daily, trend


class Daily(unittest.TestCase):
    def setUp(self):
        self.day = daily([Reading(6, 2.5), Reading(14, 9.0, 1.2), Reading(22, 4.5, 0.3)])

    def test_high(self): self.assertEqual(self.day["high"], 9.0)
    def test_low(self): self.assertEqual(self.day["low"], 2.5)
    def test_rain(self): self.assertEqual(self.day["rain_mm"], 1.5)
    def test_empty(self): self.assertRaises(ValueError, daily, [])


class Trend(unittest.TestCase):
    def test_warmer(self): self.assertEqual(trend([{"mean": 3}, {"mean": 4}, {"mean": 8}]), "warmer")
    def test_steady(self): self.assertEqual(trend([{"mean": 3}, {"mean": 3.4}]), "steady")
B
printf 'set nocompatible\nsyntax on\nset nowrap ruler background=dark t_Co=256 laststatus=2\ncolorscheme habamax\nhi Normal ctermbg=NONE\nhi EndOfBuffer ctermbg=NONE\n' > /home/dev/.vimrc
git config --global user.name Dev; git config --global user.email dev@example.com; git config --global init.defaultBranch main
rm -rf .git; git init -q; git add forecast.py; git commit -qm "Add daily summary"; touch tests/__init__.py; git add tests; git commit -qm "Test highs, lows and rain"; git commit -q --allow-empty -m "Add weekly trend"; git commit -q --allow-empty -m "Round rain totals"
