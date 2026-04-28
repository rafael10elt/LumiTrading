#property copyright "NinjaBreakout_EA"
#property version   "1.00"
#property strict

#include <Trade/Trade.mqh>

//+------------------------------------------------------------------+
//| Expert Advisor: NinjaBreakout_EA                                 |
//| Estratégia de rompimento de range com ordens pendentes           |
//+------------------------------------------------------------------+

input group "==== Horário do Range ===="
input int      RangeStartHour      = 9;      // Hora de início do range
input int      RangeStartMinute    = 0;      // Minuto de início do range
input int      RangeEndHour        = 10;     // Hora de fim do range
input int      RangeEndMinute      = 0;      // Minuto de fim do range
input int      CancelHour          = 17;     // Hora limite para cancelar pendentes não ativadas
input int      CancelMinute        = 0;      // Minuto limite para cancelar pendentes não ativadas

input group "==== Entrada e Risco ===="
input int      OffsetPoints        = 50;     // Offset em pontos para ordens pendentes
input double   LotSize             = 0.10;   // Lote fixo (se UseRiskPercent=false)
input bool     UseRiskPercent      = false;  // Usar risco percentual ao invés de lote fixo
input double   RiskPercent         = 1.0;    // Percentual do saldo para risco
input double   TPMultiplier        = 2.0;    // Multiplicador de TP baseado no tamanho do range
input long     MagicNumber         = 770011; // Magic Number único
input int      MaxSpreadPoints     = 120;    // Spread máximo permitido (pontos)
input bool     EnableTrading       = true;   // Ativa/desativa envio de ordens (mantém visual)

input group "==== Cores ===="
input color    BuyBoxColor         = clrLimeGreen; // Cor da caixa de compra/TP
input color    SellBoxColor        = clrTomato;    // Cor da caixa de venda/TP
input color    RangeBoxColor       = clrDodgerBlue;// Cor do range box
input color    EntryLineColor      = clrGold;      // Cor das linhas de entrada
input color    TPLineColor         = clrLime;      // Cor das linhas de TP
input color    SLLineColor         = clrRed;       // Cor das linhas de SL

CTrade trade;

// Estado diário
int      g_dayKey                 = -1;
bool     g_rangeReady             = false;
bool     g_ordersPlacedToday      = false;
bool     g_ordersCanceledByTime   = false;
double   g_rangeHigh              = 0.0;
double   g_rangeLow               = 0.0;
double   g_rangeSize              = 0.0;
datetime g_rangeStartTime         = 0;
datetime g_rangeEndTime           = 0;
datetime g_cancelTime             = 0;
datetime g_lastPanelUpdate        = 0;

// Níveis operacionais
double   g_buyEntry               = 0.0;
double   g_sellEntry              = 0.0;
double   g_buySL                  = 0.0;
double   g_sellSL                 = 0.0;
double   g_buyTP                  = 0.0;
double   g_sellTP                 = 0.0;

string   g_objPrefix              = "NinjaBreakout_EA_";

//+------------------------------------------------------------------+
//| Utilitários                                                       |
//+------------------------------------------------------------------+
int DayKey(datetime t)
{
   MqlDateTime dt;
   TimeToStruct(t, dt);
   return (dt.year * 10000 + dt.mon * 100 + dt.day);
}

datetime BuildTimeForToday(int hour, int minute)
{
   MqlDateTime dt;
   TimeToStruct(TimeCurrent(), dt);
   dt.hour = hour;
   dt.min = minute;
   dt.sec = 0;
   return StructToTime(dt);
}

string ObjName(string suffix)
{
   return g_objPrefix + IntegerToString(g_dayKey) + "_" + suffix;
}

double NormalizePrice(double price)
{
   return NormalizeDouble(price, (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS));
}

int CurrentSpreadPoints()
{
   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   if(ask <= 0 || bid <= 0)
      return 999999;
   return (int)MathRound((ask - bid) / _Point);
}

bool SpreadOK()
{
   int spread = CurrentSpreadPoints();
   bool ok = (spread <= MaxSpreadPoints);
   if(!ok)
      PrintFormat("[NinjaBreakout] Spread alto: %d pts (máx=%d).", spread, MaxSpreadPoints);
   return ok;
}

double NormalizeVolume(double vol)
{
   double vmin  = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   double vmax  = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);
   double vstep = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);
   if(vstep <= 0.0)
      return vmin;

   double n = MathFloor(vol / vstep) * vstep;
   n = MathMax(vmin, MathMin(vmax, n));
   return NormalizeDouble(n, 2);
}

double ComputeVolumeByRisk(double entry, double sl)
{
   double balance = AccountInfoDouble(ACCOUNT_BALANCE);
   double riskMoney = balance * (RiskPercent / 100.0);
   double stopDistance = MathAbs(entry - sl);
   if(stopDistance <= 0.0)
      return NormalizeVolume(LotSize);

   double tickSize  = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_SIZE);
   double tickValue = SymbolInfoDouble(_Symbol, SYMBOL_TRADE_TICK_VALUE);
   if(tickSize <= 0.0 || tickValue <= 0.0)
      return NormalizeVolume(LotSize);

   // Perda por lote = (distância / tickSize) * tickValue
   double lossPerLot = (stopDistance / tickSize) * tickValue;
   if(lossPerLot <= 0.0)
      return NormalizeVolume(LotSize);

   double volume = riskMoney / lossPerLot;
   return NormalizeVolume(volume);
}

double GetTradeVolume(double entry, double sl)
{
   if(UseRiskPercent)
      return ComputeVolumeByRisk(entry, sl);
   return NormalizeVolume(LotSize);
}

//+------------------------------------------------------------------+
//| Busca máxima/mínima do range via histórico M1                     |
//+------------------------------------------------------------------+
bool CalculateRangeFromHistory(datetime startT, datetime endT, double &outHigh, double &outLow)
{
   outHigh = -DBL_MAX;
   outLow  = DBL_MAX;

   if(endT <= startT)
      return false;

   MqlRates rates[];
   int copied = CopyRates(_Symbol, PERIOD_M1, startT, endT, rates);
   if(copied <= 0)
   {
      // Fallback no timeframe atual
      copied = CopyRates(_Symbol, PERIOD_CURRENT, startT, endT, rates);
      if(copied <= 0)
      {
         Print("[NinjaBreakout] Não foi possível copiar candles para cálculo do range.");
         return false;
      }
   }

   for(int i = 0; i < copied; i++)
   {
      if(rates[i].time < startT || rates[i].time > endT)
         continue;
      if(rates[i].high > outHigh) outHigh = rates[i].high;
      if(rates[i].low  < outLow)  outLow  = rates[i].low;
   }

   if(outHigh == -DBL_MAX || outLow == DBL_MAX || outHigh <= outLow)
      return false;

   return true;
}

//+------------------------------------------------------------------+
//| Objetos gráficos                                                   |
//+------------------------------------------------------------------+
void DeleteTodayObjects()
{
   string names[] =
   {
      ObjName("RANGE_BOX"), ObjName("BUY_BOX"), ObjName("SELL_BOX"),
      ObjName("BUY_ENTRY"), ObjName("SELL_ENTRY"),
      ObjName("BUY_TP"), ObjName("SELL_TP"),
      ObjName("BUY_SL"), ObjName("SELL_SL"),
      ObjName("LBL_BUY"), ObjName("LBL_SELL"),
      ObjName("LBL_TPBUY"), ObjName("LBL_TPSELL"),
      ObjName("LBL_SLBUY"), ObjName("LBL_SLSELL"),
      ObjName("INFO_PANEL")
   };

   for(int i = 0; i < ArraySize(names); i++)
      ObjectDelete(0, names[i]);
}

void DeleteAllEAObjects()
{
   int total = ObjectsTotal(0, 0, -1);
   for(int i = total - 1; i >= 0; i--)
   {
      string name = ObjectName(0, i, 0, -1);
      if(StringFind(name, g_objPrefix) == 0)
         ObjectDelete(0, name);
   }
}

void DrawRangeAndZones()
{
   DeleteTodayObjects();

   // Range box
   string rangeBox = ObjName("RANGE_BOX");
   ObjectCreate(0, rangeBox, OBJ_RECTANGLE, 0, g_rangeStartTime, g_rangeHigh, g_rangeEndTime, g_rangeLow);
   ObjectSetInteger(0, rangeBox, OBJPROP_COLOR, RangeBoxColor);
   ObjectSetInteger(0, rangeBox, OBJPROP_STYLE, STYLE_SOLID);
   ObjectSetInteger(0, rangeBox, OBJPROP_WIDTH, 1);
   ObjectSetInteger(0, rangeBox, OBJPROP_BACK, true);
   ObjectSetInteger(0, rangeBox, OBJPROP_FILL, true);

   // Caixas projetadas até TP
   string buyBox = ObjName("BUY_BOX");
   ObjectCreate(0, buyBox, OBJ_RECTANGLE, 0, g_rangeEndTime, g_rangeHigh, g_cancelTime, g_buyTP);
   ObjectSetInteger(0, buyBox, OBJPROP_COLOR, BuyBoxColor);
   ObjectSetInteger(0, buyBox, OBJPROP_BACK, true);
   ObjectSetInteger(0, buyBox, OBJPROP_FILL, true);

   string sellBox = ObjName("SELL_BOX");
   ObjectCreate(0, sellBox, OBJ_RECTANGLE, 0, g_rangeEndTime, g_rangeLow, g_cancelTime, g_sellTP);
   ObjectSetInteger(0, sellBox, OBJPROP_COLOR, SellBoxColor);
   ObjectSetInteger(0, sellBox, OBJPROP_BACK, true);
   ObjectSetInteger(0, sellBox, OBJPROP_FILL, true);

   // Linhas horizontais
   ObjectCreate(0, ObjName("BUY_ENTRY"), OBJ_HLINE, 0, 0, g_buyEntry);
   ObjectSetInteger(0, ObjName("BUY_ENTRY"), OBJPROP_COLOR, EntryLineColor);
   ObjectSetInteger(0, ObjName("BUY_ENTRY"), OBJPROP_STYLE, STYLE_DASH);

   ObjectCreate(0, ObjName("SELL_ENTRY"), OBJ_HLINE, 0, 0, g_sellEntry);
   ObjectSetInteger(0, ObjName("SELL_ENTRY"), OBJPROP_COLOR, EntryLineColor);
   ObjectSetInteger(0, ObjName("SELL_ENTRY"), OBJPROP_STYLE, STYLE_DASH);

   ObjectCreate(0, ObjName("BUY_TP"), OBJ_HLINE, 0, 0, g_buyTP);
   ObjectSetInteger(0, ObjName("BUY_TP"), OBJPROP_COLOR, TPLineColor);

   ObjectCreate(0, ObjName("SELL_TP"), OBJ_HLINE, 0, 0, g_sellTP);
   ObjectSetInteger(0, ObjName("SELL_TP"), OBJPROP_COLOR, TPLineColor);

   ObjectCreate(0, ObjName("BUY_SL"), OBJ_HLINE, 0, 0, g_buySL);
   ObjectSetInteger(0, ObjName("BUY_SL"), OBJPROP_COLOR, SLLineColor);

   ObjectCreate(0, ObjName("SELL_SL"), OBJ_HLINE, 0, 0, g_sellSL);
   ObjectSetInteger(0, ObjName("SELL_SL"), OBJPROP_COLOR, SLLineColor);

   // Labels de preço
   string txtBuy = "Buy Stop: " + DoubleToString(g_buyEntry, (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS));
   string txtSell = "Sell Stop: " + DoubleToString(g_sellEntry, (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS));
   string txtTPB = "Profit Target (Buy): " + DoubleToString(g_buyTP, (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS));
   string txtTPS = "Profit Target (Sell): " + DoubleToString(g_sellTP, (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS));
   string txtSLB = "Stop Loss (Buy): " + DoubleToString(g_buySL, (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS));
   string txtSLS = "Stop Loss (Sell): " + DoubleToString(g_sellSL, (int)SymbolInfoInteger(_Symbol, SYMBOL_DIGITS));

   ObjectCreate(0, ObjName("LBL_BUY"), OBJ_TEXT, 0, g_rangeEndTime, g_buyEntry);
   ObjectSetString(0, ObjName("LBL_BUY"), OBJPROP_TEXT, txtBuy);
   ObjectSetInteger(0, ObjName("LBL_BUY"), OBJPROP_COLOR, BuyBoxColor);

   ObjectCreate(0, ObjName("LBL_SELL"), OBJ_TEXT, 0, g_rangeEndTime, g_sellEntry);
   ObjectSetString(0, ObjName("LBL_SELL"), OBJPROP_TEXT, txtSell);
   ObjectSetInteger(0, ObjName("LBL_SELL"), OBJPROP_COLOR, SellBoxColor);

   ObjectCreate(0, ObjName("LBL_TPBUY"), OBJ_TEXT, 0, g_rangeEndTime, g_buyTP);
   ObjectSetString(0, ObjName("LBL_TPBUY"), OBJPROP_TEXT, txtTPB);
   ObjectSetInteger(0, ObjName("LBL_TPBUY"), OBJPROP_COLOR, TPLineColor);

   ObjectCreate(0, ObjName("LBL_TPSELL"), OBJ_TEXT, 0, g_rangeEndTime, g_sellTP);
   ObjectSetString(0, ObjName("LBL_TPSELL"), OBJPROP_TEXT, txtTPS);
   ObjectSetInteger(0, ObjName("LBL_TPSELL"), OBJPROP_COLOR, TPLineColor);

   ObjectCreate(0, ObjName("LBL_SLBUY"), OBJ_TEXT, 0, g_rangeEndTime, g_buySL);
   ObjectSetString(0, ObjName("LBL_SLBUY"), OBJPROP_TEXT, txtSLB);
   ObjectSetInteger(0, ObjName("LBL_SLBUY"), OBJPROP_COLOR, SLLineColor);

   ObjectCreate(0, ObjName("LBL_SLSELL"), OBJ_TEXT, 0, g_rangeEndTime, g_sellSL);
   ObjectSetString(0, ObjName("LBL_SLSELL"), OBJPROP_TEXT, txtSLS);
   ObjectSetInteger(0, ObjName("LBL_SLSELL"), OBJPROP_COLOR, SLLineColor);
}

double OpenPnlMagic()
{
   double pnl = 0.0;
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong ticket = PositionGetTicket(i);
      if(ticket == 0) continue;
      if(!PositionSelectByTicket(ticket)) continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
      if((long)PositionGetInteger(POSITION_MAGIC) != MagicNumber) continue;
      pnl += PositionGetDouble(POSITION_PROFIT);
   }
   return pnl;
}

int CountOurPendings()
{
   int count = 0;
   for(int i = OrdersTotal() - 1; i >= 0; i--)
   {
      ulong ticket = OrderGetTicket(i);
      if(ticket == 0) continue;
      if(!OrderSelect(ticket)) continue;
      if(OrderGetString(ORDER_SYMBOL) != _Symbol) continue;
      if((long)OrderGetInteger(ORDER_MAGIC) != MagicNumber) continue;
      ENUM_ORDER_TYPE type = (ENUM_ORDER_TYPE)OrderGetInteger(ORDER_TYPE);
      if(type == ORDER_TYPE_BUY_STOP || type == ORDER_TYPE_SELL_STOP)
         count++;
   }
   return count;
}

void UpdateInfoPanel()
{
   if(TimeCurrent() == g_lastPanelUpdate)
      return;
   g_lastPanelUpdate = TimeCurrent();

   string status = "Aguardando janela do range";
   datetime now = TimeCurrent();
   if(g_rangeReady) status = "Range pronto";
   if(g_ordersPlacedToday) status = "Ordens pendentes enviadas";
   if(g_ordersCanceledByTime) status = "Pendentes canceladas por horário";
   if(now >= g_rangeStartTime && now <= g_rangeEndTime) status = "Coletando range";

   double rangePts = (g_rangeSize > 0.0 ? g_rangeSize / _Point : 0.0);
   int ordens = CountOurPendings();
   double pnl = OpenPnlMagic();

   string txt;
   txt = "NinjaBreakout_EA\n";
   txt += "Status: " + status + "\n";
   txt += "Range: " + DoubleToString(rangePts, 1) + " pts\n";
   txt += "Pendentes: " + IntegerToString(ordens) + "\n";
   txt += "PnL aberto: " + DoubleToString(pnl, 2);

   string panel = ObjName("INFO_PANEL");
   if(ObjectFind(0, panel) < 0)
   {
      ObjectCreate(0, panel, OBJ_LABEL, 0, 0, 0);
      ObjectSetInteger(0, panel, OBJPROP_CORNER, CORNER_RIGHT_UPPER);
      ObjectSetInteger(0, panel, OBJPROP_XDISTANCE, 20);
      ObjectSetInteger(0, panel, OBJPROP_YDISTANCE, 30);
      ObjectSetInteger(0, panel, OBJPROP_COLOR, clrWhite);
      ObjectSetInteger(0, panel, OBJPROP_FONTSIZE, 10);
      ObjectSetString(0, panel, OBJPROP_FONT, "Consolas");
   }
   ObjectSetString(0, panel, OBJPROP_TEXT, txt);
}

//+------------------------------------------------------------------+
//| Gestão de ordens                                                  |
//+------------------------------------------------------------------+
bool HasAnyPositionMagic()
{
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong ticket = PositionGetTicket(i);
      if(ticket == 0) continue;
      if(!PositionSelectByTicket(ticket)) continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
      if((long)PositionGetInteger(POSITION_MAGIC) == MagicNumber)
         return true;
   }
   return false;
}

bool CancelAllOurPendings()
{
   bool ok = true;
   for(int i = OrdersTotal() - 1; i >= 0; i--)
   {
      ulong ticket = OrderGetTicket(i);
      if(ticket == 0) continue;
      if(!OrderSelect(ticket)) continue;
      if(OrderGetString(ORDER_SYMBOL) != _Symbol) continue;
      if((long)OrderGetInteger(ORDER_MAGIC) != MagicNumber) continue;
      ENUM_ORDER_TYPE type = (ENUM_ORDER_TYPE)OrderGetInteger(ORDER_TYPE);
      if(type != ORDER_TYPE_BUY_STOP && type != ORDER_TYPE_SELL_STOP) continue;

      if(!trade.OrderDelete(ticket))
      {
         ok = false;
         PrintFormat("[NinjaBreakout] Falha ao cancelar ordem %I64u. retcode=%d", ticket, trade.ResultRetcode());
      }
      else
         PrintFormat("[NinjaBreakout] Ordem pendente cancelada: %I64u", ticket);
   }
   return ok;
}

bool PlacePendingOrders()
{
   if(!EnableTrading)
   {
      Print("[NinjaBreakout] EnableTrading=false. Apenas visual; ordens não enviadas.");
      g_ordersPlacedToday = true;
      return true;
   }

   if(!SpreadOK())
      return false;

   if(g_ordersPlacedToday)
      return false;

   if(g_rangeSize <= 0.0)
      return false;

   double buyVol = GetTradeVolume(g_buyEntry, g_buySL);
   double sellVol = GetTradeVolume(g_sellEntry, g_sellSL);
   if(buyVol <= 0.0 || sellVol <= 0.0)
   {
      Print("[NinjaBreakout] Volume inválido para envio das ordens.");
      return false;
   }

   trade.SetExpertMagicNumber(MagicNumber);
   trade.SetDeviationInPoints(20);

   bool buyOk = trade.BuyStop(buyVol, g_buyEntry, _Symbol, g_buySL, g_buyTP, ORDER_TIME_DAY, 0, "NinjaBreakout BuyStop");
   int buyRet = trade.ResultRetcode();
   if(!buyOk)
      PrintFormat("[NinjaBreakout] Falha BuyStop. retcode=%d", buyRet);

   bool sellOk = trade.SellStop(sellVol, g_sellEntry, _Symbol, g_sellSL, g_sellTP, ORDER_TIME_DAY, 0, "NinjaBreakout SellStop");
   int sellRet = trade.ResultRetcode();
   if(!sellOk)
      PrintFormat("[NinjaBreakout] Falha SellStop. retcode=%d", sellRet);

   if(buyOk && sellOk)
   {
      g_ordersPlacedToday = true;
      PrintFormat("[NinjaBreakout] Pendentes enviadas: BuyStop=%.5f SellStop=%.5f", g_buyEntry, g_sellEntry);
      return true;
   }

   // Se uma falhar, tenta limpar a outra para evitar cenário inconsistente
   CancelAllOurPendings();
   return false;
}

//+------------------------------------------------------------------+
//| Lógica diária                                                     |
//+------------------------------------------------------------------+
void SetupDayIfNeeded()
{
   int today = DayKey(TimeCurrent());
   if(today == g_dayKey)
      return;

   g_dayKey = today;
   g_rangeReady = false;
   g_ordersPlacedToday = false;
   g_ordersCanceledByTime = false;
   g_rangeHigh = 0.0;
   g_rangeLow = 0.0;
   g_rangeSize = 0.0;
   g_buyEntry = g_sellEntry = g_buySL = g_sellSL = g_buyTP = g_sellTP = 0.0;

   g_rangeStartTime = BuildTimeForToday(RangeStartHour, RangeStartMinute);
   g_rangeEndTime   = BuildTimeForToday(RangeEndHour, RangeEndMinute);
   g_cancelTime     = BuildTimeForToday(CancelHour, CancelMinute);

   if(g_rangeEndTime <= g_rangeStartTime)
      g_rangeEndTime += 24 * 60 * 60;
   if(g_cancelTime <= g_rangeEndTime)
      g_cancelTime += 24 * 60 * 60;

   DeleteTodayObjects();
   PrintFormat("[NinjaBreakout] Novo dia inicializado. Range %s -> %s",
               TimeToString(g_rangeStartTime, TIME_MINUTES),
               TimeToString(g_rangeEndTime, TIME_MINUTES));
}

bool BuildRangeAndLevels()
{
   double hi, lo;
   if(!CalculateRangeFromHistory(g_rangeStartTime, g_rangeEndTime, hi, lo))
   {
      Print("[NinjaBreakout] Range não pôde ser calculado para hoje.");
      return false;
   }

   g_rangeHigh = NormalizePrice(hi);
   g_rangeLow  = NormalizePrice(lo);
   g_rangeSize = g_rangeHigh - g_rangeLow;
   if(g_rangeSize <= 0.0)
      return false;

   double offset = OffsetPoints * _Point;
   g_buyEntry = NormalizePrice(g_rangeHigh + offset);
   g_sellEntry = NormalizePrice(g_rangeLow - offset);

   g_buySL = NormalizePrice(g_rangeLow);
   g_sellSL = NormalizePrice(g_rangeHigh);

   double tpDistance = g_rangeSize * TPMultiplier;
   g_buyTP = NormalizePrice(g_buyEntry + tpDistance);
   g_sellTP = NormalizePrice(g_sellEntry - tpDistance);

   g_rangeReady = true;
   DrawRangeAndZones();

   PrintFormat("[NinjaBreakout] Range pronto. High=%.5f Low=%.5f Size=%.1f pts",
               g_rangeHigh, g_rangeLow, g_rangeSize / _Point);
   return true;
}

void CancelPendingsAtCutoff()
{
   if(g_ordersCanceledByTime)
      return;

   if(TimeCurrent() >= g_cancelTime)
   {
      if(CancelAllOurPendings())
      {
         g_ordersCanceledByTime = true;
         Print("[NinjaBreakout] Horário limite atingido. Pendentes canceladas.");
      }
   }
}

//+------------------------------------------------------------------+
//| Eventos                                                           |
//+------------------------------------------------------------------+
int OnInit()
{
   trade.SetExpertMagicNumber(MagicNumber);
   SetupDayIfNeeded();
   Print("[NinjaBreakout] EA inicializado com sucesso.");
   return(INIT_SUCCEEDED);
}

void OnDeinit(const int reason)
{
   DeleteAllEAObjects();
   PrintFormat("[NinjaBreakout] EA removido. reason=%d", reason);
}

void OnTick()
{
   SetupDayIfNeeded();

   datetime now = TimeCurrent();
   if(!g_rangeReady && now >= g_rangeEndTime)
      BuildRangeAndLevels();

   if(g_rangeReady && !g_ordersPlacedToday && now >= g_rangeEndTime && now < g_cancelTime)
   {
      // Evita ordens duplicadas: se já houver pendentes/posição do magic, não reenviar
      if(CountOurPendings() == 0 && !HasAnyPositionMagic())
         PlacePendingOrders();
      else
         g_ordersPlacedToday = true;
   }

   CancelPendingsAtCutoff();
   UpdateInfoPanel();
}

void OnTradeTransaction(const MqlTradeTransaction &trans,
                        const MqlTradeRequest &request,
                        const MqlTradeResult &result)
{
   if(trans.type != TRADE_TRANSACTION_DEAL_ADD)
      return;

   ulong dealTicket = trans.deal;
   if(dealTicket == 0) return;
   if(!HistoryDealSelect(dealTicket)) return;

   string symbol = HistoryDealGetString(dealTicket, DEAL_SYMBOL);
   long magic = (long)HistoryDealGetInteger(dealTicket, DEAL_MAGIC);
   if(symbol != _Symbol || magic != MagicNumber)
      return;

   long entryType = HistoryDealGetInteger(dealTicket, DEAL_ENTRY);
   long reason = HistoryDealGetInteger(dealTicket, DEAL_REASON);

   // Quando posição fecha por TP/SL, cancelamos a pendente oposta
   if(entryType == DEAL_ENTRY_OUT && (reason == DEAL_REASON_TP || reason == DEAL_REASON_SL))
   {
      PrintFormat("[NinjaBreakout] Fechamento por %s detectado. Cancelando pendente oposta.",
                  (reason == DEAL_REASON_TP ? "TP" : "SL"));
      CancelAllOurPendings();
   }
}
