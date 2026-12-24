//+------------------------------------------------------------------+
//| TrendBot.mq5                                                     |
//| EMA-crossover trend bot for MT5 with an ON/OFF chart button.     |
//|                                                                  |
//| Entry : fast EMA crosses slow EMA, in the direction of the       |
//|         long-term EMA. Checked once per closed bar.              |
//| Exit  : stop loss, trailing stop, optional take profit, or the   |
//|         EMAs crossing back.                                      |
//+------------------------------------------------------------------+
#property copyright "TrendBot"
#property version   "1.00"
#property description "Trend-following bot with risk limits and an ON/OFF button."

#include <Trade/Trade.mqh>

input group "Safety"
input bool   InpAllowLive       = false;  // Allow trading on a REAL money account
input double InpRiskPercent     = 1.0;    // Risk per trade (% of account)
input double InpMaxDailyLoss    = 3.0;    // Stop new trades after this daily loss (%)
input int    InpMaxPositions    = 3;      // Max open bot trades across all charts
input double InpMaxSpreadPctATR = 10.0;   // Max spread (% of ATR)

input group "Strategy"
input ENUM_TIMEFRAMES InpTimeframe = PERIOD_H1; // Timeframe
input int    InpFastEMA         = 20;     // Fast EMA
input int    InpSlowEMA         = 50;     // Slow EMA
input int    InpTrendEMA        = 200;    // Long-term trend EMA

input group "Exits (multiples of ATR)"
input int    InpATRPeriod       = 14;     // ATR period
input double InpStopATR         = 2.0;    // Stop loss distance
input double InpTrailATR        = 3.0;    // Trailing stop distance (0 = off)
input double InpTakeATR         = 0.0;    // Take profit distance (0 = off)

input group "Other"
input long   InpMagic           = 20261224; // Bot ID (same on every chart)

#define BTN_POWER "TrendBot_Power"
#define BTN_CLOSE "TrendBot_Close"

CTrade   trade;
int      hFast  = INVALID_HANDLE;
int      hSlow  = INVALID_HANDLE;
int      hTrend = INVALID_HANDLE;
int      hATR   = INVALID_HANDLE;
bool     botOn  = false;
bool     testing = false;
datetime lastBar = 0;
string   lastEvent = "Waiting for the next bar";

//+------------------------------------------------------------------+
//| Start / stop                                                     |
//+------------------------------------------------------------------+
int OnInit()
  {
   if(InpFastEMA < 1 || InpSlowEMA <= InpFastEMA || InpTrendEMA < 1 || InpATRPeriod < 1 ||
      InpRiskPercent <= 0 || InpRiskPercent > 5 || InpMaxDailyLoss <= 0 || InpMaxPositions < 1 ||
      InpMaxSpreadPctATR <= 0 || InpStopATR <= 0 || InpTrailATR < 0 || InpTakeATR < 0)
     {
      Print("Invalid settings. Fast EMA must be below slow EMA, risk must be 0-5%, and limits must be positive.");
      return INIT_PARAMETERS_INCORRECT;
     }

   hFast  = iMA(_Symbol, InpTimeframe, InpFastEMA, 0, MODE_EMA, PRICE_CLOSE);
   hSlow  = iMA(_Symbol, InpTimeframe, InpSlowEMA, 0, MODE_EMA, PRICE_CLOSE);
   hTrend = iMA(_Symbol, InpTimeframe, InpTrendEMA, 0, MODE_EMA, PRICE_CLOSE);
   hATR   = iATR(_Symbol, InpTimeframe, InpATRPeriod);
   if(hFast == INVALID_HANDLE || hSlow == INVALID_HANDLE || hTrend == INVALID_HANDLE || hATR == INVALID_HANDLE)
     {
      Print("Could not create the indicators.");
      return INIT_FAILED;
     }

   trade.SetExpertMagicNumber((ulong)InpMagic);
   trade.SetTypeFillingBySymbol(_Symbol);

   testing = (MQLInfoInteger(MQL_TESTER) != 0);
   lastBar = iTime(_Symbol, InpTimeframe, 0); // never act on a bar that is already running

   if(testing)
      botOn = true;
   else
     {
      // Remember the switch position across restarts, separately for each account.
      botOn = GlobalVariableCheck(SwitchKey()) && GlobalVariableGet(SwitchKey()) > 0.5;
      CreateButton(BTN_POWER, 10, 40);
      CreateButton(BTN_CLOSE, 140, 40);
      ObjectSetString(0, BTN_CLOSE, OBJPROP_TEXT, "Close trades");
      ObjectSetInteger(0, BTN_CLOSE, OBJPROP_BGCOLOR, clrDimGray);
      EventSetTimer(1);
      UpdatePanel();
     }
   return INIT_SUCCEEDED;
  }

void OnDeinit(const int reason)
  {
   EventKillTimer();
   ObjectDelete(0, BTN_POWER);
   ObjectDelete(0, BTN_CLOSE);
   if(!testing)
      Comment("");
   IndicatorRelease(hFast);
   IndicatorRelease(hSlow);
   IndicatorRelease(hTrend);
   IndicatorRelease(hATR);
  }

void OnTimer()
  {
   UpdatePanel();
  }

//+------------------------------------------------------------------+
//| Main loop: all decisions are made once, when a bar closes        |
//+------------------------------------------------------------------+
void OnTick()
  {
   datetime bar = iTime(_Symbol, InpTimeframe, 0);
   if(bar == 0 || bar == lastBar)
      return;

   double fast1, fast2, slow1, slow2, trend1, trend2, atr1, atr2;
   if(!ReadIndicator(hFast, fast1, fast2) || !ReadIndicator(hSlow, slow1, slow2) ||
      !ReadIndicator(hTrend, trend1, trend2) || !ReadIndicator(hATR, atr1, atr2) || atr1 <= 0)
      return; // data still loading: try again on the next tick
   double close1 = iClose(_Symbol, InpTimeframe, 1);
   if(close1 <= 0)
      return;

   lastBar = bar;
   if(!testing)
      SaveSwitch(); // MT5 forgets saved values that are untouched for 4 weeks

   // Open trades are looked after even when the bot is switched off.
   ManagePositions(fast1, slow1, close1, atr1);

   if(!botOn)
      return;
   bool buy  = fast2 <= slow2 && fast1 > slow1 && close1 > trend1;
   bool sell = fast2 >= slow2 && fast1 < slow1 && close1 < trend1;
   if(buy)
      TryOpen(ORDER_TYPE_BUY, atr1);
   else if(sell)
      TryOpen(ORDER_TYPE_SELL, atr1);
  }

// Values of the last two CLOSED bars: v1 = most recent, v2 = the one before.
bool ReadIndicator(const int handle, double &v1, double &v2)
  {
   v1 = 0;
   v2 = 0;
   if(BarsCalculated(handle) < InpTrendEMA + 3)
      return false;
   double buf[2];
   if(CopyBuffer(handle, 0, 1, 2, buf) != 2)
      return false;
   v2 = buf[0];
   v1 = buf[1];
   return true;
  }

//+------------------------------------------------------------------+
//| Opening trades                                                   |
//+------------------------------------------------------------------+
void TryOpen(const ENUM_ORDER_TYPE type, const double atr)
  {
   string side = (type == ORDER_TYPE_BUY) ? "BUY" : "SELL";
   string why = BlockReason();
   if(why != "")
     {
      Log(side + " signal skipped: " + why);
      return;
     }

   MqlTick tick;
   if(!SymbolInfoTick(_Symbol, tick) || tick.ask <= 0 || tick.bid <= 0)
     {
      Log(side + " signal skipped: no price");
      return;
     }
   double spread = tick.ask - tick.bid;
   if(spread > atr * InpMaxSpreadPctATR / 100.0)
     {
      Log(side + " signal skipped: spread too wide");
      return;
     }

   // Keep the stop outside the broker's minimum distance.
   double minDist  = SymbolInfoInteger(_Symbol, SYMBOL_TRADE_STOPS_LEVEL) * _Point + spread;
   double stopDist = MathMax(atr * InpStopATR, minDist);
   double dir   = (type == ORDER_TYPE_BUY) ? 1.0 : -1.0;
   double entry = (type == ORDER_TYPE_BUY) ? tick.ask : tick.bid;
   double sl = RoundPrice(entry - dir * stopDist);
   double tp = 0;
   if(InpTakeATR > 0)
      tp = RoundPrice(entry + dir * MathMax(atr * InpTakeATR, minDist));
   if(sl <= 0 || tp < 0)
     {
      Log(side + " signal skipped: invalid stop price");
      return;
     }

   double lots = LotsForRisk(type, entry, sl);
   if(lots <= 0)
     {
      Log(side + " signal skipped: smallest lot size would exceed the risk limit");
      return;
     }
   double margin = 0;
   if(!OrderCalcMargin(type, _Symbol, lots, entry, margin) ||
      margin > AccountInfoDouble(ACCOUNT_MARGIN_FREE) * 0.8)
     {
      Log(side + " signal skipped: not enough free margin");
      return;
     }

   trade.SetDeviationInPoints((ulong)MathMax(20.0, 2.0 * spread / _Point));
   if(type == ORDER_TYPE_BUY)
      trade.Buy(lots, _Symbol, 0.0, sl, tp, "TrendBot");
   else
      trade.Sell(lots, _Symbol, 0.0, sl, tp, "TrendBot");

   if(LastTradeOk())
      Log(StringFormat("%s %.2f lots opened, stop %s", side, lots, DoubleToString(sl, _Digits)));
   else
      Log(side + " order failed: " + trade.ResultRetcodeDescription());
  }

// Empty string when a new trade is allowed, otherwise the reason it is not.
string BlockReason()
  {
   string why = PermissionProblem();
   if(why != "")
      return why;

   int botTrades = 0;
   bool netting = AccountInfoInteger(ACCOUNT_MARGIN_MODE) != ACCOUNT_MARGIN_MODE_RETAIL_HEDGING;
   for(int i = PositionsTotal() - 1; i >= 0; i--)
     {
      if(PositionGetTicket(i) == 0)
         return "could not read open trades";
      bool mine = PositionGetInteger(POSITION_MAGIC) == InpMagic;
      bool here = PositionGetString(POSITION_SYMBOL) == _Symbol;
      if(mine)
         botTrades++;
      if(here && mine)
         return "already in a trade on this symbol";
      if(here && netting)
         return "you have your own trade on this symbol"; // netting would merge the two
     }
   if(botTrades >= InpMaxPositions)
      return "maximum number of open trades reached";
   if(DailyLossReached())
      return "daily loss limit reached";
   return "";
  }

string PermissionProblem()
  {
   if(testing)
      return "";
   if(AccountInfoInteger(ACCOUNT_TRADE_MODE) == ACCOUNT_TRADE_MODE_REAL && !InpAllowLive)
      return "REAL account - set 'Allow trading on a REAL money account' to true first";
   if(!TerminalInfoInteger(TERMINAL_CONNECTED))
      return "no connection to the broker";
   if(!TerminalInfoInteger(TERMINAL_TRADE_ALLOWED))
      return "press the 'Algo Trading' button in the MT5 toolbar";
   if(!MQLInfoInteger(MQL_TRADE_ALLOWED))
      return "tick 'Allow Algo Trading' in the bot's Common tab";
   if(!AccountInfoInteger(ACCOUNT_TRADE_ALLOWED) || !AccountInfoInteger(ACCOUNT_TRADE_EXPERT))
      return "the broker does not allow bots on this account";
   if(SymbolInfoInteger(_Symbol, SYMBOL_TRADE_MODE) != SYMBOL_TRADE_MODE_FULL)
      return "the broker restricts trading on this symbol";
   return "";
  }

// Whole account, including manual trades: closed today + currently floating.
bool DailyLossReached()
  {
   datetime now = TimeCurrent();
   datetime dayStart = now - now % 86400;
   if(!HistorySelect(dayStart, now + 86400))
      return true; // cannot verify, so do not trade
   double closed = 0;
   for(int i = HistoryDealsTotal() - 1; i >= 0; i--)
     {
      ulong deal = HistoryDealGetTicket(i);
      if(deal == 0)
         return true;
      long dealType = HistoryDealGetInteger(deal, DEAL_TYPE);
      if(dealType != DEAL_TYPE_BUY && dealType != DEAL_TYPE_SELL)
         continue; // deposits, withdrawals
      closed += HistoryDealGetDouble(deal, DEAL_PROFIT) + HistoryDealGetDouble(deal, DEAL_COMMISSION) +
                HistoryDealGetDouble(deal, DEAL_SWAP) + HistoryDealGetDouble(deal, DEAL_FEE);
     }
   double startBalance = AccountInfoDouble(ACCOUNT_BALANCE) - closed;
   double today = closed + AccountInfoDouble(ACCOUNT_PROFIT);
   return startBalance <= 0 || today <= -startBalance * InpMaxDailyLoss / 100.0;
  }

// Lot size that loses InpRiskPercent if the stop is hit. 0 = cannot trade safely.
double LotsForRisk(const ENUM_ORDER_TYPE type, const double entry, const double sl)
  {
   double perLot = 0;
   if(!OrderCalcProfit(type, _Symbol, 1.0, entry, sl, perLot) || perLot >= 0)
      return 0;
   double base  = MathMin(AccountInfoDouble(ACCOUNT_BALANCE), AccountInfoDouble(ACCOUNT_EQUITY));
   double money = base * InpRiskPercent / 100.0;
   double step  = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);
   if(step <= 0)
      return 0;
   double lots = MathFloor(money / -perLot / step + 1e-9) * step; // always round down
   lots = MathMin(lots, SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX));
   lots = NormalizeDouble(lots, 8);
   return (lots < SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN)) ? 0 : lots;
  }

//+------------------------------------------------------------------+
//| Managing and closing trades                                      |
//+------------------------------------------------------------------+
void ManagePositions(const double fast, const double slow, const double close1, const double atr)
  {
   for(int i = PositionsTotal() - 1; i >= 0; i--)
     {
      ulong ticket = PositionGetTicket(i);
      if(!IsMyPosition(ticket))
         continue;
      bool   isBuy = PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_BUY;
      double sl = PositionGetDouble(POSITION_SL);
      double tp = PositionGetDouble(POSITION_TP);

      if((isBuy && fast < slow) || (!isBuy && fast > slow))
        {
         trade.PositionClose(ticket);
         Log(LastTradeOk() ? "Trade closed: trend reversed"
                           : "Close failed, will retry next bar: " + trade.ResultRetcodeDescription());
         continue;
        }

      if(InpTrailATR <= 0)
         continue;
      MqlTick tick;
      if(!SymbolInfoTick(_Symbol, tick))
         continue;
      double minDist = SymbolInfoInteger(_Symbol, SYMBOL_TRADE_STOPS_LEVEL) * _Point;
      double newSL = RoundPrice(isBuy ? close1 - atr * InpTrailATR : close1 + atr * InpTrailATR);
      bool better = isBuy ? newSL > sl + _Point / 2 : (sl == 0 || newSL < sl - _Point / 2);
      bool valid  = isBuy ? newSL < tick.bid - minDist : newSL > tick.ask + minDist;
      if(newSL > 0 && better && valid)
        {
         trade.PositionModify(ticket, newSL, tp);
         if(!LastTradeOk())
            Log("Moving the stop failed: " + trade.ResultRetcodeDescription());
        }
     }
  }

void CloseMyPositions()
  {
   int failed = 0;
   for(int i = PositionsTotal() - 1; i >= 0; i--)
     {
      ulong ticket = PositionGetTicket(i);
      if(!IsMyPosition(ticket))
         continue;
      trade.PositionClose(ticket);
      if(!LastTradeOk())
         failed++;
     }
   Log(failed == 0 ? "Bot trades on this symbol closed" : "CLOSE FAILED - close the trade by hand: " + trade.ResultRetcodeDescription());
  }

// The position must already be selected by PositionGetTicket().
bool IsMyPosition(const ulong ticket)
  {
   return ticket != 0 && PositionGetInteger(POSITION_MAGIC) == InpMagic &&
          PositionGetString(POSITION_SYMBOL) == _Symbol;
  }

bool LastTradeOk()
  {
   uint code = trade.ResultRetcode();
   return code == TRADE_RETCODE_DONE || code == TRADE_RETCODE_DONE_PARTIAL ||
          code == TRADE_RETCODE_PLACED || code == TRADE_RETCODE_NO_CHANGES;
  }

double RoundPrice(const double price)
  {
   double tickSize = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
   if(tickSize <= 0)
      tickSize = _Point;
   return NormalizeDouble(MathRound(price / tickSize) * tickSize, _Digits);
  }

//+------------------------------------------------------------------+
//| ON/OFF switch and chart panel                                    |
//+------------------------------------------------------------------+
void OnChartEvent(const int id, const long &lparam, const double &dparam, const string &sparam)
  {
   if(id != CHARTEVENT_OBJECT_CLICK)
      return;
   if(sparam == BTN_POWER)
     {
      ObjectSetInteger(0, BTN_POWER, OBJPROP_STATE, false);
      string why = PermissionProblem();
      if(!botOn && why != "")
         Log("Cannot switch on: " + why);
      else
        {
         botOn = !botOn;
         SaveSwitch();
         Log(botOn ? "Switched ON, waiting for the next bar" : "Switched OFF, no new trades");
        }
     }
   else if(sparam == BTN_CLOSE)
     {
      ObjectSetInteger(0, BTN_CLOSE, OBJPROP_STATE, false);
      if(MessageBox("Switch the bot OFF and close its trades on " + _Symbol + "?", "TrendBot", MB_YESNO | MB_ICONWARNING) == IDYES)
        {
         botOn = false;
         SaveSwitch();
         CloseMyPositions();
        }
     }
   UpdatePanel();
  }

string SwitchKey()
  {
   return "TrendBot_" + IntegerToString(AccountInfoInteger(ACCOUNT_LOGIN)) + "_" + _Symbol + "_" + IntegerToString(InpMagic);
  }

void SaveSwitch()
  {
   GlobalVariableSet(SwitchKey(), botOn ? 1.0 : 0.0);
   GlobalVariablesFlush();
  }

void CreateButton(const string name, const int x, const int y)
  {
   ObjectCreate(0, name, OBJ_BUTTON, 0, 0, 0);
   ObjectSetInteger(0, name, OBJPROP_CORNER, CORNER_LEFT_LOWER);
   ObjectSetInteger(0, name, OBJPROP_XDISTANCE, x);
   ObjectSetInteger(0, name, OBJPROP_YDISTANCE, y);
   ObjectSetInteger(0, name, OBJPROP_XSIZE, 120);
   ObjectSetInteger(0, name, OBJPROP_YSIZE, 30);
   ObjectSetInteger(0, name, OBJPROP_COLOR, clrWhite);
   ObjectSetInteger(0, name, OBJPROP_SELECTABLE, false);
  }

void UpdatePanel()
  {
   if(testing)
      return;
   ObjectSetString(0, BTN_POWER, OBJPROP_TEXT, botOn ? "Bot is ON" : "Bot is OFF");
   ObjectSetInteger(0, BTN_POWER, OBJPROP_BGCOLOR, botOn ? clrGreen : clrFireBrick);
   string why = PermissionProblem();
   string state = !botOn ? "OFF" : (why == "" ? "ON" : "ON but BLOCKED: " + why);
   Comment("TrendBot: " + state + "\n" + "Last event: " + lastEvent);
   ChartRedraw();
  }

void Log(const string text)
  {
   lastEvent = TimeToString(TimeCurrent()) + "  " + text;
   Print("[", _Symbol, "] ", text);
  }
//+------------------------------------------------------------------+
