//+------------------------------------------------------------------+
//| H1TrendPullbackEA.mq5                                            |
//| H1 trend pullback with ATR brackets and balance-aware sizing.    |
//|                                                                  |
//| - Entries: evaluated once per new H1 candle, on closed bars only |
//| - Management: breakeven / trailing are checked on every tick     |
//| - Attach to ONE chart per symbol. Any chart timeframe works, all |
//|   calculations use PERIOD_H1 explicitly.                         |
//+------------------------------------------------------------------+
#property copyright "H1TrendPullbackEA"
#property version   "1.01"
#property description "H1 EMA/ADX/RSI trend pullback, ATR stops, risk-based lots."

#include <Trade\Trade.mqh>

//+------------------------------------------------------------------+
//| Inputs                                                           |
//+------------------------------------------------------------------+
input group "=== Operation ==="
input bool   EnableAutoTrading      = true;     // Allow new entries (open trades are always managed)
input ulong  MagicNumber            = 20250101; // Magic number (identifies this EA's trades)
input int    MaxOpenPositionsSymbol = 1;        // Max open positions on this symbol
input int    MaxEntryDelaySeconds   = 120;      // Skip the bar if it opened longer ago than this
input bool   VerboseLog             = true;     // Log the decision for every H1 bar

input group "=== Strategy (H1) ==="
input int    EmaFastPeriod          = 20;       // Fast EMA (pullback line)
input int    EmaMidPeriod           = 50;       // Middle EMA (trend)
input int    EmaSlowPeriod          = 200;      // Slow EMA (trend)
input int    AdxPeriod              = 14;       // ADX period
input double MinADX                 = 20.0;     // Minimum ADX
input int    RsiPeriod              = 14;       // RSI period
input double RsiLongMin             = 45.0;     // Long: RSI minimum
input double RsiLongMax             = 68.0;     // Long: RSI maximum
input double RsiShortMin            = 32.0;     // Short: RSI minimum
input double RsiShortMax            = 55.0;     // Short: RSI maximum
input int    PullbackLookback       = 3;        // Closed bars in which price must have touched the fast EMA

input group "=== Stops ==="
input int    AtrPeriod              = 14;       // ATR period
input double SL_ATR_Mult            = 1.5;      // Stop loss = x * ATR
input double TP_ATR_Mult            = 2.5;      // Take profit = x * ATR
input double BreakevenTriggerR      = 1.0;      // Move SL to breakeven at this many R (0 = off)
input double BreakevenBufferR       = 0.05;     // Breakeven buffer, as a fraction of R
input bool   UseTrailingStop        = false;    // Trail the stop after breakeven
input double Trail_ATR_Mult         = 1.5;      // Trailing distance = x * ATR
input double TrailStep_ATR_Mult     = 0.1;      // Minimum trailing step = x * ATR

input group "=== Risk ==="
input double RiskPercent            = 1.5;      // Target risk per trade, % of balance
input double HardMaxRiskPercent     = 5.0;      // Absolute risk cap per trade, % of balance
input double MinFreeMarginPercent   = 30.0;     // Free margin to keep after entry, % of equity
input int    MaxSpreadPoints        = 0;        // Max spread in points (0 = automatic check below)
input double AutoSpreadPercentOfSL  = 15.0;     // Automatic check: max spread, % of SL distance (0 = off)
input int    MaxDeviationPoints     = 0;        // Max slippage in points (0 = 5% of SL distance)

input group "=== Daily loss stop (whole account, server day) ==="
input bool   DailyDrawdownStop      = true;     // Stop new entries after the daily loss limit
input double MaxDailyLossPercent    = 5.0;      // Daily loss limit, % of balance
input bool   CloseOnDailyStop       = false;    // Also close this EA's position when the limit is hit

input group "=== Trading hours (server time) ==="
input bool   UseTimeFilter          = false;    // Restrict entry hours
input int    TradeStartHour         = 7;        // First hour, inclusive (0-23)
input int    TradeEndHour           = 20;       // Last hour, exclusive (0-23); start > end spans midnight

//+------------------------------------------------------------------+
//| Globals                                                          |
//+------------------------------------------------------------------+
CTrade   g_trade;

int      g_hEmaFast = INVALID_HANDLE;
int      g_hEmaMid  = INVALID_HANDLE;
int      g_hEmaSlow = INVALID_HANDLE;
int      g_hAdx     = INVALID_HANDLE;
int      g_hRsi     = INVALID_HANDLE;
int      g_hAtr     = INVALID_HANDLE;

datetime g_barTime    = 0;      // open time of the current H1 bar
bool     g_barDone    = true;   // the current bar has been processed
int      g_sendTries  = 0;      // order attempts on the current bar
string   g_waitReason = "";     // why evaluation of the bar is still pending

double   g_atr        = 0.0;    // ATR of the last closed bar, used by trade management
datetime g_atrBar     = 0;
datetime g_nextModify = 0;      // back-off after a failed modify/close

double   g_dayNet     = 0.0;    // realised trading result of the server day
datetime g_dayNetTime = 0;      // when g_dayNet was last calculated
datetime g_dayNetDay  = 0;
bool     g_dayNetDirty= true;
datetime g_breachSince= 0;      // first time the daily limit was seen as breached
datetime g_stopDay    = 0;      // server day on which trading was stopped

// Totals for the summary printed when the EA stops
int      g_cntBars = 0, g_cntSkipped = 0, g_cntRead = 0, g_cntTrend = 0;
int      g_cntAdx = 0, g_cntRsi = 0, g_cntSignals = 0, g_cntOrders = 0;
string   g_lastProblem = "none";

#define MAX_SEND_TRIES 3

//+------------------------------------------------------------------+
//| Helpers                                                          |
//+------------------------------------------------------------------+
void LogProblem(const string text)
  {
   g_lastProblem = text;
   Log(text);
  }

void Log(const string text)
  {
   Print("[", _Symbol, " #", MagicNumber, "] ", text);
  }

void LogVerbose(const string text)
  {
   if(VerboseLog)
      Log(text);
  }

double TickSize()
  {
   double tick = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
   return (tick > 0.0) ? tick : _Point;
  }

// Round to a valid price. mode: 0 = nearest, 1 = up, -1 = down.
// Index and metal tick sizes can differ from _Point, so digits alone are not enough.
double NormalizePrice(const double price, const int mode = 0)
  {
   double tick  = TickSize();
   double units = price / tick;
   if(mode > 0)
      units = MathCeil(units - 1e-7);
   else if(mode < 0)
      units = MathFloor(units + 1e-7);
   else
      units = MathRound(units);
   return NormalizeDouble(units * tick, _Digits);
  }

int VolumeDigits(const double step)
  {
   int digits = 0;
   double value = step;
   while(digits < 8 && MathAbs(value - MathRound(value)) > 1e-8)
     {
      value *= 10.0;
      digits++;
     }
   return digits;
  }

// Always rounds down, so rounding can never increase the risk.
double FloorVolume(const double lots, const double step)
  {
   return NormalizeDouble(MathFloor(lots / step + 1e-9) * step, VolumeDigits(step));
  }

datetime ServerDay()
  {
   datetime now = TimeCurrent();
   return (datetime)(now - now % 86400);
  }

bool IsHedging()
  {
   return AccountInfoInteger(ACCOUNT_MARGIN_MODE) == ACCOUNT_MARGIN_MODE_RETAIL_HEDGING;
  }

string DailyStopKey()
  {
   return "H1TP_STOP_" + (string)AccountInfoInteger(ACCOUNT_LOGIN) + "_" + (string)MagicNumber;
  }

//+------------------------------------------------------------------+
//| Initialisation                                                   |
//+------------------------------------------------------------------+
bool InputsValid()
  {
   string err = "";
   if(MaxOpenPositionsSymbol < 1)
      err = "MaxOpenPositionsSymbol must be at least 1";
   else if(MaxEntryDelaySeconds < 1 || MaxEntryDelaySeconds >= 3600)
      err = "MaxEntryDelaySeconds must be 1-3599";
   else if(EmaFastPeriod < 1 || EmaFastPeriod >= EmaMidPeriod || EmaMidPeriod >= EmaSlowPeriod)
      err = "EMA periods must satisfy fast < middle < slow";
   else if(AdxPeriod < 1 || RsiPeriod < 1 || AtrPeriod < 1 || PullbackLookback < 1)
      err = "indicator periods and PullbackLookback must be at least 1";
   else if(RsiLongMin >= RsiLongMax || RsiShortMin >= RsiShortMax)
      err = "RSI minimum must be below RSI maximum";
   else if(SL_ATR_Mult <= 0.0 || TP_ATR_Mult <= 0.0)
      err = "SL_ATR_Mult and TP_ATR_Mult must be positive";
   else if(BreakevenTriggerR < 0.0 || BreakevenBufferR < 0.0 ||
           (BreakevenTriggerR > 0.0 && BreakevenBufferR >= BreakevenTriggerR))
      err = "BreakevenBufferR must be at least 0 and below BreakevenTriggerR";
   else if(UseTrailingStop && (BreakevenTriggerR <= 0.0 || Trail_ATR_Mult <= 0.0 || TrailStep_ATR_Mult < 0.0))
      err = "trailing needs breakeven enabled, Trail_ATR_Mult > 0 and TrailStep_ATR_Mult >= 0";
   else if(RiskPercent <= 0.0 || HardMaxRiskPercent <= 0.0 || HardMaxRiskPercent > 100.0)
      err = "RiskPercent and HardMaxRiskPercent must be positive (hard maximum up to 100)";
   else if(MinFreeMarginPercent < 0.0 || MinFreeMarginPercent >= 100.0)
      err = "MinFreeMarginPercent must be 0-99";
   else if(MaxSpreadPoints < 0 || AutoSpreadPercentOfSL < 0.0 || MaxDeviationPoints < 0)
      err = "spread and deviation limits cannot be negative";
   else if(DailyDrawdownStop && MaxDailyLossPercent <= 0.0)
      err = "MaxDailyLossPercent must be positive";
   else if(UseTimeFilter && (TradeStartHour < 0 || TradeStartHour > 23 || TradeEndHour < 0 || TradeEndHour > 23))
      err = "trading hours must be 0-23";

   if(err == "")
      return true;
   Log("Invalid inputs: " + err);
   return false;
  }

int OnInit()
  {
   if(!InputsValid())
      return INIT_PARAMETERS_INCORRECT;

   g_hEmaFast = iMA(_Symbol, PERIOD_H1, EmaFastPeriod, 0, MODE_EMA, PRICE_CLOSE);
   g_hEmaMid  = iMA(_Symbol, PERIOD_H1, EmaMidPeriod, 0, MODE_EMA, PRICE_CLOSE);
   g_hEmaSlow = iMA(_Symbol, PERIOD_H1, EmaSlowPeriod, 0, MODE_EMA, PRICE_CLOSE);
   g_hAdx     = iADX(_Symbol, PERIOD_H1, AdxPeriod);
   g_hRsi     = iRSI(_Symbol, PERIOD_H1, RsiPeriod, PRICE_CLOSE);
   g_hAtr     = iATR(_Symbol, PERIOD_H1, AtrPeriod);
   if(g_hEmaFast == INVALID_HANDLE || g_hEmaMid == INVALID_HANDLE || g_hEmaSlow == INVALID_HANDLE ||
      g_hAdx == INVALID_HANDLE || g_hRsi == INVALID_HANDLE || g_hAtr == INVALID_HANDLE)
     {
      Log("Could not create an indicator handle, error " + (string)GetLastError());
      return INIT_FAILED;
     }

   g_trade.SetExpertMagicNumber(MagicNumber);
   g_trade.SetMarginMode();
   g_trade.SetTypeFillingBySymbol(_Symbol);
   g_trade.LogLevel(LOG_LEVEL_ERRORS);

   // The bar in progress counts as processed: the first entry can only come on
   // the next H1 open, so attaching the EA or rebooting the VPS never enters mid-candle.
   g_barTime = iTime(_Symbol, PERIOD_H1, 0);
   g_barDone = true;
   g_atrBar  = 0;
   g_dayNetDirty = true;
   g_breachSince = 0;

   // Restore a daily stop that was active before a restart.
   g_stopDay = 0;
   if(!MQLInfoInteger(MQL_TESTER) && GlobalVariableCheck(DailyStopKey()))
      g_stopDay = (datetime)(long)GlobalVariableGet(DailyStopKey());

   Log(StringFormat("Started: %s account, balance %.2f %s, digits %d, tick size %s, lots %s-%s step %s, auto trading %s",
                    IsHedging() ? "hedging" : "netting",
                    AccountInfoDouble(ACCOUNT_BALANCE), AccountInfoString(ACCOUNT_CURRENCY), _Digits,
                    DoubleToString(TickSize(), _Digits),
                    DoubleToString(SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN), 2),
                    DoubleToString(SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX), 2),
                    DoubleToString(SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP), 2),
                    EnableAutoTrading ? "ON" : "OFF"));
   if(RiskPercent > HardMaxRiskPercent)
      Log("RiskPercent is above HardMaxRiskPercent; the hard maximum will be used");
   if(!IsHedging() && MaxOpenPositionsSymbol > 1)
      Log("Netting account: only one position per symbol is possible, using 1");
   return INIT_SUCCEEDED;
  }

void ReleaseHandle(int &handle)
  {
   if(handle != INVALID_HANDLE)
      IndicatorRelease(handle);
   handle = INVALID_HANDLE;
  }

void OnDeinit(const int reason)
  {
   ReleaseHandle(g_hEmaFast);
   ReleaseHandle(g_hEmaMid);
   ReleaseHandle(g_hEmaSlow);
   ReleaseHandle(g_hAdx);
   ReleaseHandle(g_hRsi);
   ReleaseHandle(g_hAtr);
   Log(StringFormat("SUMMARY: H1 bars %d, skipped %d, read %d | passed trend %d > ADX %d > RSI %d > pullback (signals) %d | orders %d",
                    g_cntBars, g_cntSkipped, g_cntRead, g_cntTrend, g_cntAdx, g_cntRsi, g_cntSignals, g_cntOrders));
   Log("SUMMARY: last problem: " + g_lastProblem);
   Log("Stopped, reason code " + (string)reason);
  }

//+------------------------------------------------------------------+
//| Main loop                                                        |
//+------------------------------------------------------------------+
void OnTick()
  {
   bool dailyStop = DailyStopActive();
   ManagePositions(CloseOnDailyStop && dailyStop && g_stopDay == ServerDay());   // confirmed stops only

   // --- New bar guard ---
   datetime bar = iTime(_Symbol, PERIOD_H1, 0);
   if(bar == 0)
      return;                       // history not ready
   if(bar != g_barTime)
     {
      bool firstSeen = (g_barTime == 0);
      g_barTime    = bar;
      g_barDone    = firstSeen;     // unknown history at start: wait for the next bar
      g_sendTries  = 0;
      g_waitReason = "";
      if(!firstSeen)
         g_cntBars++;
     }
   if(g_barDone)
      return;

   // A late first tick (reconnect, frozen feed) must not cause a mid-candle entry.
   if(TimeCurrent() - g_barTime > MaxEntryDelaySeconds)
     {
      g_barDone = true;
      g_cntSkipped++;
      LogProblem("Bar skipped: entry window passed" + (g_waitReason == "" ? "" : " (" + g_waitReason + ")"));
      return;
     }
   g_barDone = EvaluateBar(dailyStop);
  }

// Another chart's deals also arrive here, so the daily result stays account-wide.
void OnTradeTransaction(const MqlTradeTransaction &trans,
                        const MqlTradeRequest &request,
                        const MqlTradeResult &result)
  {
   if(trans.type == TRADE_TRANSACTION_DEAL_ADD)
      g_dayNetDirty = true;
  }

//+------------------------------------------------------------------+
//| Entry logic. Returns true when the bar is finished, false to try |
//| again on the next tick (data not ready, or order cleanly refused)|
//+------------------------------------------------------------------+
bool EvaluateBar(const bool dailyStop)
  {
   if(!EnableAutoTrading)
     {
      LogVerbose("No entry: EnableAutoTrading is off");
      return true;
     }
   if(dailyStop)
     {
      LogVerbose("No entry: daily loss limit reached, trading resumes next server day");
      return true;
     }
   if(!WithinTradingHours())
     {
      LogVerbose("No entry: outside trading hours");
      return true;
     }

   string why = "";
   if(!TradingPermitted(why))
     {
      LogProblem("No entry: " + why);
      return true;
     }
   if(!PositionSlotFree(why))
     {
      LogVerbose("No entry: " + why);
      return true;
     }

   int    direction = 0;
   double atr = 0.0;
   string info = "";
   if(!ReadSignal(direction, atr, info))
     {
      g_waitReason = info;
      return false;
     }
   if(direction == 0)
     {
      LogVerbose("No signal: " + info);
      return true;
     }
   return OpenTrade(direction, atr, info);
  }

bool WithinTradingHours()
  {
   if(!UseTimeFilter || TradeStartHour == TradeEndHour)
      return true;
   MqlDateTime t;
   TimeToStruct(TimeCurrent(), t);
   if(TradeStartHour < TradeEndHour)
      return t.hour >= TradeStartHour && t.hour < TradeEndHour;
   return t.hour >= TradeStartHour || t.hour < TradeEndHour;
  }

bool TradingPermitted(string &why)
  {
   if(MQLInfoInteger(MQL_TESTER))
      return true;                  // there is no live server connection in the tester
   if(!TerminalInfoInteger(TERMINAL_CONNECTED))
      why = "terminal is not connected to the broker";
   else if(!TerminalInfoInteger(TERMINAL_TRADE_ALLOWED))
      why = "the Algo Trading button is off";
   else if(!MQLInfoInteger(MQL_TRADE_ALLOWED))
      why = "'Allow Algo Trading' is off in this EA's settings (Common tab)";
   else if(!AccountInfoInteger(ACCOUNT_TRADE_ALLOWED))
      why = "trading is disabled for this account (investor password?)";
   else if(!AccountInfoInteger(ACCOUNT_TRADE_EXPERT))
      why = "the broker does not allow Expert Advisors on this account";
   else
      return true;
   return false;
  }

// Duplicate-order protection.
bool PositionSlotFree(string &why)
  {
   bool hedging = IsHedging();
   int  limit   = hedging ? MaxOpenPositionsSymbol : 1;
   int  used    = 0;

   for(int i = PositionsTotal() - 1; i >= 0; i--)
     {
      ulong ticket = PositionGetTicket(i);
      if(ticket == 0 || PositionGetString(POSITION_SYMBOL) != _Symbol)
         continue;
      if((ulong)PositionGetInteger(POSITION_MAGIC) == MagicNumber)
         used++;
      else if(!hedging)
        {
         // On netting accounts our order would merge into this position.
         why = "another position on this symbol is open (netting account)";
         return false;
        }
     }
   // Orders that were sent but not yet turned into a position.
   for(int i = OrdersTotal() - 1; i >= 0; i--)
     {
      ulong ticket = OrderGetTicket(i);
      if(ticket != 0 && OrderGetString(ORDER_SYMBOL) == _Symbol &&
         (ulong)OrderGetInteger(ORDER_MAGIC) == MagicNumber)
         used++;
     }

   if(used >= limit)
     {
      why = StringFormat("%d of %d allowed positions in use", used, limit);
      return false;
     }
   return true;
  }

//+------------------------------------------------------------------+
//| Signal                                                           |
//+------------------------------------------------------------------+
bool ReadBuffer(const int handle, const int count, double &values[])
  {
   ArraySetAsSeries(values, true);
   if(CopyBuffer(handle, 0, 1, count, values) != count)   // starts at bar 1: closed bars only
      return false;
   for(int i = 0; i < count; i++)
      if(!MathIsValidNumber(values[i]) || values[i] == EMPTY_VALUE)
         return false;
   return true;
  }

// Returns false while data is not ready. direction: 1 = long, -1 = short, 0 = none.
// In every array below index 0 is bar 1, the last CLOSED bar.
bool ReadSignal(int &direction, double &atr, string &info)
  {
   direction = 0;

   int bars = Bars(_Symbol, PERIOD_H1);
   if(bars < 2 * EmaSlowPeriod)
     {
      info = StringFormat("only %d H1 bars loaded, %d needed", bars, 2 * EmaSlowPeriod);
      return false;
     }
   int count = MathMax(PullbackLookback, 2);
   MqlRates rates[];
   double emaFast[], emaMid[], emaSlow[], adx[], rsi[], atrBuf[];
   ArraySetAsSeries(rates, true);
   if(CopyRates(_Symbol, PERIOD_H1, 1, count, rates) != count ||
      !ReadBuffer(g_hEmaFast, count, emaFast) || !ReadBuffer(g_hEmaMid, 1, emaMid) ||
      !ReadBuffer(g_hEmaSlow, 1, emaSlow) || !ReadBuffer(g_hAdx, 1, adx) ||
      !ReadBuffer(g_hRsi, 2, rsi) || !ReadBuffer(g_hAtr, 1, atrBuf) || atrBuf[0] <= 0.0)
     {
      info = "price or indicator data is not ready";
      return false;
     }
   // Live only, and only AFTER the copies above: the Strategy Tester calculates an
   // indicator when its buffer is read, so waiting for BarsCalculated before
   // reading would block every bar of a backtest.
   if(!MQLInfoInteger(MQL_TESTER) &&
      (BarsCalculated(g_hEmaFast) < bars || BarsCalculated(g_hEmaMid) < bars ||
       BarsCalculated(g_hEmaSlow) < bars || BarsCalculated(g_hAdx) < bars ||
       BarsCalculated(g_hRsi) < bars || BarsCalculated(g_hAtr) < bars))
     {
      info = "indicators are still calculating";
      return false;
     }
   atr = atrBuf[0];

   double open1  = rates[0].open;
   double close1 = rates[0].close;

   // Pullback: at least one of the last PullbackLookback closed bars touched the
   // fast EMA. The signal bar then has to close back on the trend side of it, in
   // the trend direction. A touch by the signal bar itself is a rejection candle;
   // a touch by an earlier bar is a pullback bounce.
   bool touchedFromAbove = false, touchedFromBelow = false;
   for(int i = 0; i < PullbackLookback; i++)
     {
      if(rates[i].low <= emaFast[i])
         touchedFromAbove = true;
      if(rates[i].high >= emaFast[i])
         touchedFromBelow = true;
     }

   bool upTrend   = emaMid[0] > emaSlow[0] && close1 > emaMid[0];
   bool downTrend = emaMid[0] < emaSlow[0] && close1 < emaMid[0];
   bool strong    = adx[0] >= MinADX;
   bool rsiLong   = rsi[0] >= RsiLongMin && rsi[0] <= RsiLongMax && rsi[0] > rsi[1];
   bool rsiShort  = rsi[0] >= RsiShortMin && rsi[0] <= RsiShortMax && rsi[0] < rsi[1];
   bool trigLong  = touchedFromAbove && close1 > emaFast[0] && close1 > open1;
   bool trigShort = touchedFromBelow && close1 < emaFast[0] && close1 < open1;

   if(upTrend && strong && rsiLong && trigLong)
      direction = 1;
   else if(downTrend && strong && rsiShort && trigShort)
      direction = -1;

   // Funnel: how many bars pass each filter in turn
   g_cntRead++;
   if(upTrend || downTrend)
     {
      g_cntTrend++;
      if(strong)
        {
         g_cntAdx++;
         if(upTrend ? rsiLong : rsiShort)
            g_cntRsi++;
        }
     }
   if(direction != 0)
      g_cntSignals++;

   bool rsiOk  = upTrend ? rsiLong : rsiShort;
   bool trigOk = upTrend ? trigLong : trigShort;
   string state = (upTrend || downTrend)
                  ? StringFormat("trend %s, ADX %s, RSI %s, pullback %s", upTrend ? "UP" : "DOWN",
                                 strong ? "ok" : "no", rsiOk ? "ok" : "no", trigOk ? "ok" : "no")
                  : "no trend";
   info = StringFormat("%s | close %s, ADX %.1f, RSI %.1f (prev %.1f), ATR %s", state,
                       DoubleToString(close1, _Digits), adx[0], rsi[0], rsi[1],
                       DoubleToString(atr, _Digits));
   return true;
  }

//+------------------------------------------------------------------+
//| Position sizing                                                  |
//+------------------------------------------------------------------+
// Loss in account currency for 1.0 lot if the stop is hit. Some brokers report a
// wrong tick value for indices, so it is cross-checked with the terminal's own
// profit calculation and the larger (safer) result is used.
double LossPerLot(const ENUM_ORDER_TYPE type, const double price, const double sl)
  {
   double tickValue = MathMax(SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE),
                              SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE_LOSS));
   double slPoints  = MathAbs(price - sl) / _Point;
   double byTicks   = slPoints * _Point / TickSize() * tickValue;

   double profit = 0.0;
   double byCalc = 0.0;
   if(OrderCalcProfit(type, _Symbol, 1.0, price, sl, profit))
      byCalc = MathAbs(profit);
   return MathMax(byTicks, byCalc);
  }

bool CalculateLots(const ENUM_ORDER_TYPE type, const double price, const double sl,
                   double &lots, string &why)
  {
   lots = 0.0;
   string ccy        = AccountInfoString(ACCOUNT_CURRENCY);
   double balance    = AccountInfoDouble(ACCOUNT_BALANCE);
   double equity     = AccountInfoDouble(ACCOUNT_EQUITY);
   double freeMargin = AccountInfoDouble(ACCOUNT_MARGIN_FREE);
   double minLot     = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   double maxLot     = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);
   double step       = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);
   double lossPerLot = LossPerLot(type, price, sl);

   if(balance <= 0.0 || equity <= 0.0)
     {
      why = "account balance or equity is zero";
      return false;
     }
   if(minLot <= 0.0 || maxLot <= 0.0 || step <= 0.0 || lossPerLot <= 0.0)
     {
      why = "broker returned invalid volume or tick value data";
      return false;
     }

   // --- 1. Risk ---
   double hardMoney = balance * HardMaxRiskPercent / 100.0;
   double riskMoney = MathMin(balance * RiskPercent / 100.0, hardMoney);
   lots = FloorVolume(riskMoney / lossPerLot, step);
   if(lots < minLot)
     {
      // The target risk is smaller than the smallest tradable size. minLot is
      // accepted only while its loss stays inside the hard maximum.
      double minLoss = minLot * lossPerLot;
      if(minLoss > hardMoney)
        {
         why = StringFormat("BALANCE TOO SMALL: minimum lot %s would lose %.2f %s at the stop (%.1f%% of balance), hard maximum is %.2f %s (%.1f%%). Balance needed: about %.2f %s",
                            DoubleToString(minLot, VolumeDigits(step)), minLoss, ccy, minLoss / balance * 100.0,
                            hardMoney, ccy, HardMaxRiskPercent, minLoss / HardMaxRiskPercent * 100.0, ccy);
         return false;
        }
      Log(StringFormat("Small balance: using minimum lot, risk is %.2f%% instead of %.2f%%",
                       minLoss / balance * 100.0, RiskPercent));
      lots = minLot;
     }
   lots = MathMin(lots, FloorVolume(maxLot, step));

   // --- 2. Broker limit on total volume in one direction ---
   double volumeLimit = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_LIMIT);
   if(volumeLimit > 0.0)
     {
      double openVolume = 0.0;
      long   side = (type == ORDER_TYPE_BUY) ? POSITION_TYPE_BUY : POSITION_TYPE_SELL;
      for(int i = PositionsTotal() - 1; i >= 0; i--)
         if(PositionGetTicket(i) != 0 && PositionGetString(POSITION_SYMBOL) == _Symbol &&
            PositionGetInteger(POSITION_TYPE) == side)
            openVolume += PositionGetDouble(POSITION_VOLUME);
      lots = MathMin(lots, FloorVolume(MathMax(volumeLimit - openVolume, 0.0), step));
      if(lots < minLot)
        {
         why = "broker volume limit for this symbol is used up";
         return false;
        }
     }

   // --- 3. Margin: keep MinFreeMarginPercent of equity free after entry ---
   double marginBudget = freeMargin - equity * MinFreeMarginPercent / 100.0;
   double margin = 0.0;
   if(!OrderCalcMargin(type, _Symbol, lots, price, margin))
     {
      why = "OrderCalcMargin failed, error " + (string)GetLastError();
      return false;
     }
   if(margin > marginBudget)
     {
      double reduced = (marginBudget > 0.0) ? FloorVolume(lots * marginBudget / margin, step) : 0.0;
      reduced = MathMax(reduced, minLot);
      if(!OrderCalcMargin(type, _Symbol, reduced, price, margin) || margin > marginBudget)
        {
         why = StringFormat("NOT ENOUGH MARGIN: %s lots need %.2f %s, but only %.2f %s may be used (free %.2f, keeping %.0f%% of equity free)",
                            DoubleToString(reduced, VolumeDigits(step)), margin, ccy,
                            MathMax(marginBudget, 0.0), ccy, freeMargin, MinFreeMarginPercent);
         return false;
        }
      Log(StringFormat("Lots reduced from %s to %s to protect free margin",
                       DoubleToString(lots, VolumeDigits(step)), DoubleToString(reduced, VolumeDigits(step))));
      lots = reduced;
     }
   return true;
  }

//+------------------------------------------------------------------+
//| Order placement. Returns true when the bar is finished.          |
//+------------------------------------------------------------------+
bool OpenTrade(const int direction, const double atr, const string info)
  {
   bool   isBuy = (direction > 0);
   string side  = isBuy ? "BUY" : "SELL";

   long mode = SymbolInfoInteger(_Symbol, SYMBOL_TRADE_MODE);
   if(mode != SYMBOL_TRADE_MODE_FULL &&
      !(isBuy && mode == SYMBOL_TRADE_MODE_LONGONLY) && !(!isBuy && mode == SYMBOL_TRADE_MODE_SHORTONLY))
     {
      LogProblem(side + " signal skipped: the broker does not allow this direction on the symbol now");
      return true;
     }

   MqlTick tick;
   if(!SymbolInfoTick(_Symbol, tick) || tick.bid <= 0.0 || tick.ask <= 0.0)
     {
      g_waitReason = "no valid quote";
      return false;
     }

   double price  = isBuy ? tick.ask : tick.bid;
   double sl     = NormalizePrice(price - direction * SL_ATR_Mult * atr);
   double tp     = NormalizePrice(price + direction * TP_ATR_Mult * atr);
   double slDist = MathAbs(price - sl);
   double spread = tick.ask - tick.bid;

   // --- Spread ---
   double maxSpread = (MaxSpreadPoints > 0) ? MaxSpreadPoints * _Point : slDist * AutoSpreadPercentOfSL / 100.0;
   if(maxSpread > 0.0 && spread > maxSpread + _Point * 0.1)
     {
      LogProblem(StringFormat("%s signal skipped: spread %.0f points is above the limit of %.0f",
                       side, spread / _Point, maxSpread / _Point));
      return true;
     }

   // --- Broker minimum stop distance (measured from the closing side of the spread) ---
   double minDist = SymbolInfoInteger(_Symbol, SYMBOL_TRADE_STOPS_LEVEL) * _Point;
   if(sl <= 0.0 || tp <= 0.0 || slDist - spread <= minDist || MathAbs(tp - price) <= minDist)
     {
      LogProblem(side + " signal skipped: SL or TP is closer than the broker's minimum stop distance");
      return true;
     }

   // --- Size ---
   ENUM_ORDER_TYPE type = isBuy ? ORDER_TYPE_BUY : ORDER_TYPE_SELL;
   double lots = 0.0;
   string why  = "";
   if(!CalculateLots(type, price, sl, lots, why))
     {
      LogProblem(side + " signal NOT traded: " + why);
      return true;
     }

   // --- Send ---
   int deviation = (MaxDeviationPoints > 0) ? MaxDeviationPoints
                                            : (int)MathMax(1.0, MathRound(slDist * 0.05 / _Point));
   g_trade.SetDeviationInPoints((ulong)deviation);
   g_sendTries++;
   bool sent = g_trade.PositionOpen(_Symbol, type, lots, price, sl, tp, "H1TrendPullback");
   uint code = g_trade.ResultRetcode();

   if(sent && (code == TRADE_RETCODE_DONE || code == TRADE_RETCODE_DONE_PARTIAL || code == TRADE_RETCODE_PLACED))
     {
      g_cntOrders++;
      Log(StringFormat("%s %s lots at %s, SL %s, TP %s, risk %.2f %s | %s", side,
                       DoubleToString(lots, VolumeDigits(SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP))),
                       DoubleToString(g_trade.ResultPrice() > 0.0 ? g_trade.ResultPrice() : price, _Digits),
                       DoubleToString(sl, _Digits), DoubleToString(tp, _Digits),
                       lots * LossPerLot(type, price, sl), AccountInfoString(ACCOUNT_CURRENCY), info));
      return true;
     }

   LogProblem(StringFormat("%s order failed (attempt %d): %u %s", side, g_sendTries, code,
                    g_trade.ResultRetcodeDescription()));

   // Retry only clear refusals. After a timeout or lost connection the order may
   // have been executed, so sending again could open a duplicate.
   if((code == TRADE_RETCODE_REQUOTE || code == TRADE_RETCODE_PRICE_CHANGED || code == TRADE_RETCODE_PRICE_OFF) &&
      g_sendTries < MAX_SEND_TRIES)
     {
      g_waitReason = "order was refused because the price moved";
      return false;
     }
   return true;
  }

//+------------------------------------------------------------------+
//| Trade management                                                 |
//+------------------------------------------------------------------+
double CurrentAtr()
  {
   datetime bar = iTime(_Symbol, PERIOD_H1, 0);
   if(bar != g_atrBar || g_atr <= 0.0)
     {
      double buf[];
      if(ReadBuffer(g_hAtr, 1, buf) && buf[0] > 0.0)
        {
         g_atr    = buf[0];
         g_atrBar = bar;
        }
     }
   return g_atr;
  }

void CloseTicket(const ulong ticket, const string reason)
  {
   Log(StringFormat("Closing position #%I64u: %s", ticket, reason));
   if(!g_trade.PositionClose(ticket) || g_trade.ResultRetcode() != TRADE_RETCODE_DONE)
     {
      Log(StringFormat("Close result: %u %s", g_trade.ResultRetcode(), g_trade.ResultRetcodeDescription()));
      g_nextModify = TimeCurrent() + 10;
     }
  }

void MoveStop(const ulong ticket, const double sl, const double tp, const string reason)
  {
   if(g_trade.PositionModify(ticket, sl, tp) &&
      (g_trade.ResultRetcode() == TRADE_RETCODE_DONE || g_trade.ResultRetcode() == TRADE_RETCODE_NO_CHANGES))
     {
      Log(StringFormat("Position #%I64u: %s, SL %s", ticket, reason, DoubleToString(sl, _Digits)));
      return;
     }
   Log(StringFormat("Position #%I64u: %s failed: %u %s", ticket, reason,
                    g_trade.ResultRetcode(), g_trade.ResultRetcodeDescription()));
   g_nextModify = TimeCurrent() + 10;     // do not hammer the server on every tick
  }

void ManagePositions(const bool closeAll)
  {
   if(PositionsTotal() == 0 || TimeCurrent() < g_nextModify)
      return;
   if(!TerminalInfoInteger(TERMINAL_TRADE_ALLOWED) || !MQLInfoInteger(MQL_TRADE_ALLOWED))
      return;

   for(int i = PositionsTotal() - 1; i >= 0; i--)
     {
      ulong ticket = PositionGetTicket(i);
      if(ticket == 0 || PositionGetString(POSITION_SYMBOL) != _Symbol ||
         (ulong)PositionGetInteger(POSITION_MAGIC) != MagicNumber)
         continue;
      if(closeAll)
         CloseTicket(ticket, "daily loss limit reached");
      else
         ManageOne(ticket);
     }
  }

// Works from the position itself and keeps no private state, so it carries on
// correctly after a restart: an SL on the losing side of the entry means
// breakeven is still pending, and the distance between them is R.
void ManageOne(const ulong ticket)
  {
   bool   isBuy = (PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_BUY);
   int    dir   = isBuy ? 1 : -1;
   double open  = PositionGetDouble(POSITION_PRICE_OPEN);
   double sl    = PositionGetDouble(POSITION_SL);
   double tp    = PositionGetDouble(POSITION_TP);

   MqlTick tick;
   if(!SymbolInfoTick(_Symbol, tick) || tick.bid <= 0.0 || tick.ask <= 0.0)
      return;
   double price   = isBuy ? tick.bid : tick.ask;   // price at which the position would close
   double minDist = MathMax(SymbolInfoInteger(_Symbol, SYMBOL_TRADE_STOPS_LEVEL),
                            SymbolInfoInteger(_Symbol, SYMBOL_TRADE_FREEZE_LEVEL)) * _Point;

   // --- A position without a stop is never acceptable: restore it ---
   if(sl <= 0.0)
     {
      double atr = CurrentAtr();
      if(atr <= 0.0)
         return;
      double restored = NormalizePrice(open - dir * SL_ATR_Mult * atr);
      if(dir * (price - restored) <= 0.0)
         CloseTicket(ticket, "stop loss was missing and price is already beyond it");
      else if(dir * (price - restored) > minDist)
         MoveStop(ticket, restored, tp, "missing stop loss restored");
      return;
     }

   // The broker refuses changes while price is inside the freeze level.
   double freeze = SymbolInfoInteger(_Symbol, SYMBOL_TRADE_FREEZE_LEVEL) * _Point;
   if(freeze > 0.0 && (MathAbs(price - sl) <= freeze || (tp > 0.0 && MathAbs(tp - price) <= freeze)))
      return;

   double tickSize = TickSize();
   double risk     = dir * (open - sl);

   // --- Breakeven ---
   if(risk > tickSize * 0.5)
     {
      if(BreakevenTriggerR <= 0.0 || dir * (price - open) < BreakevenTriggerR * risk)
         return;
      double be = NormalizePrice(open + dir * BreakevenBufferR * risk, dir);   // round in our favour
      if(dir * (price - be) > minDist)
         MoveStop(ticket, be, tp, "moved to breakeven");
      return;
     }

   // --- Trailing, only after breakeven ---
   if(!UseTrailingStop)
      return;
   double atr = CurrentAtr();
   if(atr <= 0.0)
      return;
   double trail   = NormalizePrice(price - dir * Trail_ATR_Mult * atr);
   double minStep = MathMax(TrailStep_ATR_Mult * atr, tickSize);
   if(dir * (trail - sl) >= minStep - tickSize * 0.1 && dir * (price - trail) > minDist)
      MoveStop(ticket, trail, tp, "trailing");
  }

//+------------------------------------------------------------------+
//| Daily loss stop                                                  |
//+------------------------------------------------------------------+
// Realised result of all trading on the account today. Deposits, withdrawals
// and credits are not trading results and are left out.
void RefreshDayNet(const datetime day)
  {
   datetime now = TimeCurrent();
   if(!g_dayNetDirty && g_dayNetDay == day && now - g_dayNetTime < 60)
      return;
   if(!HistorySelect(day, now + 86400))
      return;
   double net = 0.0;
   for(int i = HistoryDealsTotal() - 1; i >= 0; i--)
     {
      ulong deal = HistoryDealGetTicket(i);
      if(deal == 0)
         continue;
      long type = HistoryDealGetInteger(deal, DEAL_TYPE);
      if(type == DEAL_TYPE_BALANCE || type == DEAL_TYPE_CREDIT ||
         type == DEAL_TYPE_BONUS || type == DEAL_TYPE_CORRECTION)
         continue;
      net += HistoryDealGetDouble(deal, DEAL_PROFIT) + HistoryDealGetDouble(deal, DEAL_SWAP) +
             HistoryDealGetDouble(deal, DEAL_COMMISSION) + HistoryDealGetDouble(deal, DEAL_FEE);
     }
   g_dayNet      = net;
   g_dayNetDay   = day;
   g_dayNetTime  = now;
   g_dayNetDirty = false;
  }

// Daily loss = realised today + floating now, against the balance before today's
// trades. Once confirmed it holds until the next server day, also after a restart.
bool DailyStopActive()
  {
   if(!DailyDrawdownStop)
      return false;
   datetime day = ServerDay();
   if(g_stopDay == day)
      return true;

   RefreshDayNet(day);
   double base = AccountInfoDouble(ACCOUNT_BALANCE) - g_dayNet;
   double loss = -(g_dayNet + AccountInfoDouble(ACCOUNT_PROFIT));
   if(base <= 0.0 || loss < base * MaxDailyLossPercent / 100.0)
     {
      g_breachSince = 0;
      return false;
     }

   // While a trade is closing, its loss can briefly appear both as realised and as
   // floating. Hold off entries, but wait a few seconds before stopping the day.
   datetime now = TimeCurrent();
   if(g_breachSince == 0)
      g_breachSince = now;
   if(now - g_breachSince < 3)
     {
      g_dayNetDirty = true;
      return true;
     }

   g_stopDay = day;
   if(!MQLInfoInteger(MQL_TESTER))
      GlobalVariableSet(DailyStopKey(), (double)(long)day);
   Log(StringFormat("DAILY LOSS LIMIT: down %.2f %s (%.2f%%). No new entries until the next server day",
                    loss, AccountInfoString(ACCOUNT_CURRENCY), loss / base * 100.0));
   return true;
  }
//+------------------------------------------------------------------+
