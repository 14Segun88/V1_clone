//+------------------------------------------------------------------+
//|                                                    V1_clone.mq5  |
//|  Clone of V1.ex5 based on "Исходник.docx" spec (no license net). |
//|  Strategy: MA10/MA50 cross + 50 pip offset, RSI(14) 30..70,      |
//|  new bar entry, TP=155 pips, averaging x1.5, step>=150 pips.     |
//|  Two simultaneous chains (BUY & SELL) on one magic. Chain TP is  |
//|  recalculated so total profit == 155 pips of total chain lot.    |
//+------------------------------------------------------------------+
#property copyright "Clone for testing purposes"
#property version   "1.00"
#property strict

#include <Trade\Trade.mqh>
#include <Trade\PositionInfo.mqh>
#include <Trade\SymbolInfo.mqh>

//================== INPUTS ========================================
input string  InpLicense            = "111111111111111"; // Лицензия (не проверяется в клоне)
input bool    InpDryMode            = false;             // Сушка: не открывать новые, только сопровождать
input bool    InpEnableBuy          = true;              // Сделки BUY вкл
input bool    InpEnableSell         = true;              // Сделки SELL вкл
input string  InpTimeStart          = "00:30";           // Начало торгов HH:MM
input string  InpTimeEnd            = "23:30";           // Окончание торгов HH:MM
input bool    InpCloseOnSessionEnd  = false;             // Закрывать по окончанию торгов
input bool    InpWaitNewBar         = true;              // Ждать открытия новой свечи

input double  InpStartLotBuy        = 0.003;             // Стартовый лот BUY
input bool    InpAutoLotBuy         = true;              // Автолот BUY (depo/1000*value)
input int     InpMaxOrdersBuy       = 100;               // Макс. ордеров в цепочке BUY

input double  InpStartLotSell       = 0.003;             // Стартовый лот SELL
input bool    InpAutoLotSell        = true;              // Автолот SELL
input int     InpMaxOrdersSell      = 100;               // Макс. ордеров в цепочке SELL

input long    InpMagic              = 1000;              // Magic number

input int     InpMA_FastPeriod      = 10;                // MA fast
input int     InpMA_SlowPeriod      = 50;                // MA slow
input ENUM_MA_METHOD InpMA_Method   = MODE_SMA;          // MA method
input ENUM_APPLIED_PRICE InpMA_Price= PRICE_CLOSE;       // MA price

input int     InpRSI_Period         = 14;                // RSI period
input double  InpRSI_Low            = 30.0;              // RSI lower bound
input double  InpRSI_High           = 70.0;              // RSI upper bound

input int     InpCrossOffsetPips    = 50;                // Отход от пересечения MA, пипсы
input int     InpTakeProfitPips     = 155;               // TP цепочки, пипсы
input int     InpAvgStepPips        = 150;               // Минимальный шаг усреднения, пипсы
input double  InpAvgMultiplier      = 1.5;               // Коэффициент увеличения лота

input int     InpCrossLookbackBars  = 200;               // Поиск последнего пересечения в барах
input bool    InpUsePoints          = false;             // Считать в ПУНКТАХ (true) или в ПИПСАХ (false)

//================== GLOBALS =======================================
CTrade         trade;
CPositionInfo  pos;
CSymbolInfo    sym;

int    hMAfast = INVALID_HANDLE;
int    hMAslow = INVALID_HANDLE;
int    hRSI    = INVALID_HANDLE;

double PipSize       = 0.0;   // 1 pip in price
int    PipsToPoints  = 1;     // 1 pip = N points (10 on 5-digit, 1 on 4-digit)
datetime LastBarTime = 0;

//================== HELPERS =======================================
double NormalizeLot(double lot)
{
   double step = sym.LotsStep();
   double mn   = sym.LotsMin();
   double mx   = sym.LotsMax();
   if(step <= 0) step = 0.01;
   lot = MathFloor(lot/step) * step;
   if(lot < mn) lot = mn;
   if(lot > mx) lot = mx;
   return NormalizeDouble(lot, 2);
}

double CalcStartLot(bool isBuy)
{
   double base   = isBuy ? InpStartLotBuy  : InpStartLotSell;
   bool   isAuto = isBuy ? InpAutoLotBuy   : InpAutoLotSell;
   if(!isAuto) return NormalizeLot(base);
   double balance = AccountInfoDouble(ACCOUNT_BALANCE);
   // ТЗ: depo/1000 * value, расчёт центового счёта.
   // На центовом счёте баланс уже в "центах" → формула даёт нужный лот.
   double lot = (balance / 1000.0) * base;
   return NormalizeLot(lot);
}

bool ParseHHMM(const string s, int &hh, int &mm)
{
   hh=0; mm=0;
   int colon = StringFind(s, ":");
   if(colon <= 0) return false;
   hh = (int)StringToInteger(StringSubstr(s, 0, colon));
   mm = (int)StringToInteger(StringSubstr(s, colon+1));
   return true;
}

bool InTradingTime()
{
   datetime now = TimeCurrent();
   MqlDateTime t; TimeToStruct(now, t);
   int curMin = t.hour*60 + t.min;
   int sh=0,sm=0,eh=0,em=0;
   ParseHHMM(InpTimeStart, sh, sm);
   ParseHHMM(InpTimeEnd,   eh, em);
   int sMin = sh*60+sm, eMin = eh*60+em;
   if(sMin == eMin) return true;
   if(sMin <  eMin) return (curMin >= sMin && curMin <  eMin);
   return (curMin >= sMin || curMin < eMin); // окно через полночь
}

bool IsNewBar()
{
   datetime t = (datetime)SeriesInfoInteger(_Symbol, _Period, SERIES_LASTBAR_DATE);
   if(t != LastBarTime){ LastBarTime = t; return true; }
   return false;
}

// MA & RSI on closed bar (shift=1)
bool GetIndicators(double &maFast, double &maSlow, double &rsi)
{
   double bufFast[2], bufSlow[2], bufRsi[2];
   if(CopyBuffer(hMAfast,0,1,1,bufFast) != 1) return false;
   if(CopyBuffer(hMAslow,0,1,1,bufSlow) != 1) return false;
   if(CopyBuffer(hRSI,   0,1,1,bufRsi ) != 1) return false;
   maFast = bufFast[0];
   maSlow = bufSlow[0];
   rsi    = bufRsi[0];
   return true;
}

// Find last MA10/MA50 cross and check price has moved >= offset pips from cross price
// dir: +1 = up cross (fast crossed above slow), -1 = down cross
bool LastCrossOk(int dir)
{
   int bars = MathMin(InpCrossLookbackBars, Bars(_Symbol,_Period)-2);
   if(bars < 3) return false;
   double f[], s[];
   if(CopyBuffer(hMAfast,0,1,bars,f) != bars) return false;
   if(CopyBuffer(hMAslow,0,1,bars,s) != bars) return false;
   // arrays: f[0]=oldest? CopyBuffer with start=1,count=bars → index 0 = bar shift (bars), index bars-1 = bar shift 1
   // We scan from newest closed bar (last index) backward
   for(int i=bars-1; i>0; --i)
   {
      double fPrev=f[i-1], sPrev=s[i-1], fCur=f[i], sCur=s[i];
      bool up   = (fPrev <= sPrev && fCur >  sCur);
      bool down = (fPrev >= sPrev && fCur <  sCur);
      if((dir>0 && up) || (dir<0 && down))
      {
         double crossPrice = sCur; // price at cross bar (slow MA value)
         double curPrice   = (dir>0 ? sym.Bid() : sym.Ask());
         double diffPips   = MathAbs(curPrice - crossPrice) / PipSize;
         // direction-consistent: for up cross, price must be ABOVE crossPrice by offset
         if(dir>0 && (curPrice - crossPrice) >= InpCrossOffsetPips*PipSize) return true;
         if(dir<0 && (crossPrice - curPrice) >= InpCrossOffsetPips*PipSize) return true;
         return false; // нашли последний кросс — но цена не отошла
      }
   }
   return false;
}

//================== CHAIN STATE ===================================
struct ChainInfo
{
   int    count;       // ордеров в цепочке
   double totalLot;    // суммарный лот
   double weightedPrice; // средневзвешенная цена открытия
   double lastLot;     // лот последнего ордера
   double lastPrice;   // цена последнего ордера
   datetime lastTime;  // время последнего ордера
};

void CollectChain(ENUM_POSITION_TYPE type, ChainInfo &ci)
{
   ci.count=0; ci.totalLot=0; ci.weightedPrice=0;
   ci.lastLot=0; ci.lastPrice=0; ci.lastTime=0;
   double sumPV=0;
   int total = PositionsTotal();
   for(int i=0;i<total;i++)
   {
      ulong ticket = PositionGetTicket(i);
      if(ticket==0) continue;
      if(!pos.SelectByTicket(ticket)) continue;
      if(pos.Symbol() != _Symbol) continue;
      if(pos.Magic()  != InpMagic) continue;
      if(pos.PositionType() != type) continue;
      double v = pos.Volume();
      double p = pos.PriceOpen();
      datetime t = (datetime)pos.Time();
      ci.count++;
      ci.totalLot += v;
      sumPV += v*p;
      if(t > ci.lastTime){ ci.lastTime=t; ci.lastLot=v; ci.lastPrice=p; }
   }
   if(ci.totalLot>0) ci.weightedPrice = sumPV / ci.totalLot;
}

//================== TP MANAGEMENT =================================
// Recalc TP for all positions of given type so that chain profit == TP pips of total lot
void UpdateChainTP(ENUM_POSITION_TYPE type)
{
   ChainInfo ci; CollectChain(type, ci);
   if(ci.count==0) return;
   double tpPrice;
   if(type==POSITION_TYPE_BUY)
      tpPrice = ci.weightedPrice + InpTakeProfitPips*PipSize;
   else
      tpPrice = ci.weightedPrice - InpTakeProfitPips*PipSize;
   tpPrice = NormalizeDouble(tpPrice, _Digits);

   int total = PositionsTotal();
   for(int i=0;i<total;i++)
   {
      ulong ticket = PositionGetTicket(i);
      if(ticket==0) continue;
      if(!pos.SelectByTicket(ticket)) continue;
      if(pos.Symbol()!=_Symbol || pos.Magic()!=InpMagic) continue;
      if(pos.PositionType()!=type) continue;
      double curTP = pos.TakeProfit();
      if(MathAbs(curTP - tpPrice) < PipSize*0.1) continue;
      trade.PositionModify(ticket, pos.StopLoss(), tpPrice);
   }
}

//================== ENTRY / AVERAGING =============================
void TryOpenOrAverage(bool isBuy)
{
   ENUM_POSITION_TYPE type = isBuy ? POSITION_TYPE_BUY : POSITION_TYPE_SELL;
   int  dir  = isBuy ? +1 : -1;
   int  maxN = isBuy ? InpMaxOrdersBuy : InpMaxOrdersSell;
   if(maxN <= 0) return;

   double maF, maS, rsi;
   if(!GetIndicators(maF, maS, rsi)) return;

   // RSI gate
   if(rsi < InpRSI_Low || rsi > InpRSI_High) return;

   // Trend gate
   if(isBuy  && !(maF > maS)) return;
   if(!isBuy && !(maF < maS)) return;

   ChainInfo ci; CollectChain(type, ci);

   if(ci.count == 0)
   {
      // Start order: require last cross + offset
      if(!LastCrossOk(dir)) return;
      double lot = CalcStartLot(isBuy);
      double price = isBuy ? sym.Ask() : sym.Bid();
      double tp = isBuy ? price + InpTakeProfitPips*PipSize
                        : price - InpTakeProfitPips*PipSize;
      tp = NormalizeDouble(tp, _Digits);
      bool ok = isBuy
         ? trade.Buy (lot, _Symbol, 0.0, 0.0, tp, "V1 start BUY")
         : trade.Sell(lot, _Symbol, 0.0, 0.0, tp, "V1 start SELL");
      if(!ok) PrintFormat("Open %s failed: %d %s", isBuy?"BUY":"SELL",
                          trade.ResultRetcode(), trade.ResultRetcodeDescription());
      return;
   }

   // Averaging
   if(ci.count >= maxN) return;
   double curPrice = isBuy ? sym.Ask() : sym.Bid();
   double distPips = MathAbs(curPrice - ci.lastPrice) / PipSize;
   if(distPips < InpAvgStepPips) return;
   // Only if price moved against the chain
   if(isBuy  && curPrice >= ci.lastPrice) return;
   if(!isBuy && curPrice <= ci.lastPrice) return;

   double newLot = NormalizeLot(ci.lastLot * InpAvgMultiplier);
   if(newLot <= 0) return;

   bool ok = isBuy
      ? trade.Buy (newLot, _Symbol, 0.0, 0.0, 0.0, "V1 avg BUY")
      : trade.Sell(newLot, _Symbol, 0.0, 0.0, 0.0, "V1 avg SELL");
   if(!ok){ PrintFormat("Avg %s failed: %d %s", isBuy?"BUY":"SELL",
                        trade.ResultRetcode(), trade.ResultRetcodeDescription()); return; }
   UpdateChainTP(type);
}

//================== SESSION CLOSE =================================
void CloseAllByMagic()
{
   int total = PositionsTotal();
   for(int i=total-1; i>=0; --i)
   {
      ulong ticket = PositionGetTicket(i);
      if(ticket==0) continue;
      if(!pos.SelectByTicket(ticket)) continue;
      if(pos.Symbol()!=_Symbol || pos.Magic()!=InpMagic) continue;
      trade.PositionClose(ticket);
   }
}

//================== INIT/DEINIT/TICK ==============================
int OnInit()
{
   if(StringLen(InpLicense) != 15)
      Print("WARN: лицензия не 15 символов (в клоне не проверяется).");

   if(!sym.Name(_Symbol)) { Print("Symbol init failed"); return INIT_FAILED; }
   sym.RefreshRates();

   int digits = (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS);
   double point = SymbolInfoDouble(_Symbol, SYMBOL_POINT);
   PipsToPoints = (InpUsePoints) ? 1 : ((digits==3 || digits==5) ? 10 : 1);
   PipSize = point * PipsToPoints;

   hMAfast = iMA(_Symbol,_Period,InpMA_FastPeriod,0,InpMA_Method,InpMA_Price);
   hMAslow = iMA(_Symbol,_Period,InpMA_SlowPeriod,0,InpMA_Method,InpMA_Price);
   hRSI    = iRSI(_Symbol,_Period,InpRSI_Period,PRICE_CLOSE);
   if(hMAfast==INVALID_HANDLE || hMAslow==INVALID_HANDLE || hRSI==INVALID_HANDLE)
   { Print("Indicator init failed"); return INIT_FAILED; }

   trade.SetExpertMagicNumber(InpMagic);
   trade.SetTypeFillingBySymbol(_Symbol);
   trade.SetDeviationInPoints(20);

   PrintFormat("V1_clone init OK. Mode=%s PipSize=%.*f (unit=%d points). Symbol=%s TF=%s",
               (InpUsePoints?"POINTS":"PIPS"), digits, PipSize, PipsToPoints, _Symbol, EnumToString(_Period));
   return INIT_SUCCEEDED;
}

void OnDeinit(const int reason)
{
   if(hMAfast!=INVALID_HANDLE) IndicatorRelease(hMAfast);
   if(hMAslow!=INVALID_HANDLE) IndicatorRelease(hMAslow);
   if(hRSI   !=INVALID_HANDLE) IndicatorRelease(hRSI);
}

void OnTick()
{
   sym.RefreshRates();

   // Always keep chain TP in sync (in case of manual edits / partial fills)
   UpdateChainTP(POSITION_TYPE_BUY);
   UpdateChainTP(POSITION_TYPE_SELL);

   bool newBar = IsNewBar();

   // Session-end behavior
   if(!InTradingTime())
   {
      if(InpCloseOnSessionEnd) CloseAllByMagic();
      return;
   }

   if(InpWaitNewBar && !newBar) return;
   if(InpDryMode) return; // только сопровождение, без новых входов

   if(InpEnableBuy)  TryOpenOrAverage(true);
   if(InpEnableSell) TryOpenOrAverage(false);
}
//+------------------------------------------------------------------+
