# TrendBot for MT5

A trend-following robot (Expert Advisor) that trades by itself while its chart button says **Bot is ON**.

**No bot guarantees profit.** This strategy has not been shown to make money. It loses in sideways markets, and settings that worked in the past can fail later. Backtest it, then run it on a demo account before using real money.

## Install

You need MT5 for Windows, or a Windows VPS. The phone app cannot run bots.

1. In MT5, choose **File > Open Data Folder**, then open `MQL5/Experts`.
2. Copy `TrendBot.mq5` there.
3. Double-click it to open MetaEditor, then press **F7**. It should report 0 errors. The code has not been through MetaEditor yet, so if you see errors, they need fixing before you go further.
4. Back in MT5, right-click **Expert Advisors** in the Navigator and choose **Refresh**.

## Backtest first

1. Press **Ctrl+R** to open the Strategy Tester and pick **TrendBot**.
2. Choose a symbol, timeframe **H1**, at least 2-3 years, and "Every tick based on real ticks".
3. Repeat for each symbol you want to trade. Look at the drawdown and number of trades, not only the profit.

The ON/OFF button is not used in the tester; the bot is always on there.

## Run it on a demo account

1. Log in to a **demo** account and open a chart for each symbol you want to trade, such as XAUUSD, EURUSD and US30. Names vary by broker.
2. Drag **TrendBot** onto each chart and tick **Allow Algo Trading**.
3. Press **Algo Trading** in the MT5 toolbar so it turns green.
4. Press the **Bot is OFF** button on the chart. It turns green and says **Bot is ON**.

The text on the chart shows the bot's state and why a signal was skipped. The **Experts** tab has the full log.

| Action | What happens |
|---|---|
| Switch the bot OFF | No new trades. Open bot trades are still managed and closed by its rules. |
| Press **Close trades** | Switches the bot off and closes its trades on that symbol. |
| Close MT5 or lose power | The bot stops. Stop losses stay with the broker, but stop trailing. |
| Restart MT5 | The bot remembers whether it was ON. |

To run around the clock, MT5 must stay open, so use a VPS.

## How it trades

It checks once per closed H1 bar, so expect few trades, and days with none.

- **Buy:** the 20 EMA crosses above the 50 EMA while price is above the 200 EMA.
- **Sell:** the 20 EMA crosses below the 50 EMA while price is below the 200 EMA.
- **Exit:** stop loss at 2 x ATR, a trailing stop at 3 x ATR, or the EMAs crossing back.

## Safety limits

| Setting | Default | Meaning |
|---|---|---|
| Allow trading on a REAL money account | false | The bot refuses real accounts until you change this |
| Risk per trade | 1% | Sets the lot size from the stop distance |
| Stop new trades after this daily loss | 3% | Counts the whole account, including your manual trades |
| Max open bot trades | 3 | Across all charts |
| Max spread | 10% of ATR | Skips trades when the spread is too wide |

- If the smallest lot would risk more than your limit, the trade is skipped. On small accounts this can happen often, especially with gold and indices.
- Price can jump past a stop loss during news or over a weekend, so a loss can be larger than 1%.
- The daily limit blocks new trades. It does not close open ones, so a day's total loss can go beyond 3%.
- Keep the same Bot ID on every chart, or the limit on open trades will not cover them all.
