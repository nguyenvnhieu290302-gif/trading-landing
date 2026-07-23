//+------------------------------------------------------------------+
//|              SMART BASKET RECOVERY EA - v3.0                     |
//|              OPTIMIZED PROFIT/LOSS MANAGEMENT                    |
//|              MT5 - XAUUSD                                        |
//+------------------------------------------------------------------+

#property strict

#include <Trade/Trade.mqh>

CTrade trade;


//==================================================================
// INPUTS - GRID & INITIAL
//==================================================================

input group "INITIAL GRID"
input double LotSize = 0.10;
input double GridStep = 0.50;
input int InitialOrdersPerSide = 5;

input group "PROFIT/LOSS MANAGEMENT"
input double TargetProfitPerOrder = 5.0;      // USD profit target per order
input double TotalBasketProfit = 20.0;        // Total basket profit target (USD)
input double MaxTotalLoss = -10.0;            // Max total loss before close all (USD)
input double RecoveryTrigger = -5.0;          // Trigger recovery at this loss (USD)

input group "REVERSAL & RECOVERY"
input double ReversalDistance = 0.50;
input double RecoveryLot = 0.10;
input double RecoveryGridStep = 0.50;
input int MaxRecoveryOrders = 20;

input group "SPREAD & TIMING"
input int MaxSpreadPoints = 500;
input int NewBasketDelaySeconds = 3;

input group "IDENTIFICATION"
input ulong MagicNumber = 3692026;


//==================================================================
// ENUM STATE
//==================================================================

enum BASKET_STATE
{
   STATE_IDLE = 0,
   STATE_INITIAL,
   STATE_BUY_ACTIVE,
   STATE_SELL_ACTIVE,
   STATE_RECOVERY_BUY,
   STATE_RECOVERY_SELL,
   STATE_HEDGE_ACTIVE
};


//==================================================================
// STRUCT FOR ORDER TRACKING
//==================================================================

struct OrderInfo
{
   ulong ticket;
   double entryPrice;
   double entryLot;
   datetime entryTime;
   bool isClosed;
};

struct BasketStats
{
   double totalProfit;
   double totalLoss;
   double netProfit;
   int openPositions;
   int closedPositions;
   double openLot;
};


//==================================================================
// GLOBAL VARIABLES
//==================================================================

BASKET_STATE BasketState = STATE_IDLE;
double BasketAnchor = 0.0;
double FirstPositionPrice = 0.0;
double LastRecoveryPrice = 0.0;
double BestPrice = 0.0;
int RecoveryOrdersCount = 0;
datetime LastBasketCloseTime = 0;
bool RecoveryActive = false;
bool HedgeActive = false;

OrderInfo openOrders[];
BasketStats basketStats;


//==================================================================
// INIT
//==================================================================

int OnInit()
{
   trade.SetExpertMagicNumber(MagicNumber);

   Print("======================================");
   Print("SMART BASKET RECOVERY EA v3.0");
   Print("======================================");
   Print("Symbol: ", _Symbol);
   Print("Lot Size: ", LotSize);
   Print("Grid Step: ", GridStep);
   Print("Target Profit/Order: ", TargetProfitPerOrder, " USD");
   Print("Total Basket Profit: ", TotalBasketProfit, " USD");
   Print("Max Total Loss: ", MaxTotalLoss, " USD");
   Print("Recovery Trigger: ", RecoveryTrigger, " USD");
   Print("======================================");

   return INIT_SUCCEEDED;
}


//==================================================================
// ON TICK
//==================================================================

void OnTick()
{
   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);

   if(bid <= 0 || ask <= 0)
      return;

   // SPREAD CHECK
   double spreadPoints = (ask - bid) / _Point;
   if(spreadPoints > MaxSpreadPoints)
      return;

   // UPDATE BASKET STATS
   UpdateBasketStats();

   // =========================================
   // CRITICAL: CHECK BASKET LOSS LIMITS
   // =========================================
   if(basketStats.netProfit <= MaxTotalLoss)
   {
      Print(
         "🔴 CRITICAL LOSS LIMIT HIT: ",
         DoubleToString(basketStats.netProfit, 2), " USD"
      );
      CloseEntireBasket("LOSS LIMIT EXCEEDED");
      return;
   }

   // =========================================
   // IF NO POSITIONS & NO PENDING
   // =========================================
   if(CountMyPositions() == 0 && CountMyPendingOrders() == 0)
   {
      BasketState = STATE_IDLE;
      RecoveryActive = false;
      HedgeActive = false;
      RecoveryOrdersCount = 0;

      if(TimeCurrent() - LastBasketCloseTime >= NewBasketDelaySeconds)
      {
         CreateInitialGrid();
      }
      return;
   }

   // =========================================
   // CHECK BASKET PROFIT TARGET
   // =========================================
   if(basketStats.netProfit >= TotalBasketProfit)
   {
      Print(
         "💰 BASKET PROFIT TARGET HIT: ",
         DoubleToString(basketStats.netProfit, 2), " USD"
      );
      CloseEntireBasket("PROFIT TARGET");
      return;
   }

   // DETECT FIRST POSITION
   DetectFirstPosition();

   // MANAGE INITIAL POSITION
   ManageInitialPosition();

   // MANAGE RECOVERY
   if(BasketState == STATE_BUY_ACTIVE || BasketState == STATE_SELL_ACTIVE)
   {
      ManageRecovery();
   }

   // CLOSE PROFITABLE ORDERS (INDIVIDUAL CLOSE)
   CloseIndividualProfitableOrders();
}


//==================================================================
// UPDATE BASKET STATS
//==================================================================

void UpdateBasketStats()
{
   basketStats.totalProfit = 0;
   basketStats.totalLoss = 0;
   basketStats.netProfit = 0;
   basketStats.openPositions = 0;
   basketStats.openLot = 0;

   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong ticket = PositionGetTicket(i);
      if(ticket == 0) continue;
      if(!PositionSelectByTicket(ticket)) continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
      if(PositionGetInteger(POSITION_MAGIC) != MagicNumber) continue;

      double profit = PositionGetDouble(POSITION_PROFIT);
      double swap = PositionGetDouble(POSITION_SWAP);
      double posNetProfit = profit + swap;
      double lot = PositionGetDouble(POSITION_VOLUME);

      basketStats.openPositions++;
      basketStats.openLot += lot;

      if(posNetProfit >= 0)
         basketStats.totalProfit += posNetProfit;
      else
         basketStats.totalLoss += posNetProfit;

      basketStats.netProfit += posNetProfit;
   }

   if(EnableLogging)
   {
      Print(
         "📊 BASKET: ",
         "Profit=", DoubleToString(basketStats.totalProfit, 2), " | ",
         "Loss=", DoubleToString(basketStats.totalLoss, 2), " | ",
         "Net=", DoubleToString(basketStats.netProfit, 2), " | ",
         "Positions=", basketStats.openPositions, " | ",
         "State=", EnumToString(BasketState)
      );
   }
}


//==================================================================
// CLOSE INDIVIDUAL PROFITABLE ORDERS
//==================================================================

void CloseIndividualProfitableOrders()
{
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong ticket = PositionGetTicket(i);
      if(ticket == 0) continue;
      if(!PositionSelectByTicket(ticket)) continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
      if(PositionGetInteger(POSITION_MAGIC) != MagicNumber) continue;

      double profit = PositionGetDouble(POSITION_PROFIT);
      double swap = PositionGetDouble(POSITION_SWAP);
      double posProfit = profit + swap;

      // Close if individual order reached target profit
      if(posProfit >= TargetProfitPerOrder)
      {
         Print(
            "✅ CLOSE PROFITABLE ORDER - Ticket: ", ticket,
            " | Profit: ", DoubleToString(posProfit, 2), " USD"
         );
         trade.PositionClose(ticket);
         Sleep(100);
      }
   }
}


//==================================================================
// CREATE INITIAL GRID
//==================================================================

void CreateInitialGrid()
{
   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);

   BasketAnchor = NormalizePrice((bid + ask) / 2.0);
   double lot = NormalizeLot(LotSize);

   Print("📍 Creating Initial Grid | Anchor: ", DoubleToString(BasketAnchor, _Digits));

   // BUY STOP
   for(int i = 1; i <= InitialOrdersPerSide; i++)
   {
      double price = BasketAnchor + (GridStep * i);
      price = NormalizePrice(price);

      if(trade.BuyStop(lot, price, _Symbol, 0, 0, ORDER_TIME_GTC, 0, "INITIAL_BUY"))
      {
         Print("   ✅ BUY STOP @ ", DoubleToString(price, _Digits));
      }
   }

   // SELL STOP
   for(int i = 1; i <= InitialOrdersPerSide; i++)
   {
      double price = BasketAnchor - (GridStep * i);
      price = NormalizePrice(price);

      if(trade.SellStop(lot, price, _Symbol, 0, 0, ORDER_TIME_GTC, 0, "INITIAL_SELL"))
      {
         Print("   ✅ SELL STOP @ ", DoubleToString(price, _Digits));
      }
   }

   BasketState = STATE_INITIAL;
}


//==================================================================
// DETECT FIRST POSITION
//==================================================================

void DetectFirstPosition()
{
   if(BasketState != STATE_INITIAL)
      return;

   int buyCount = CountPositionsByType(POSITION_TYPE_BUY);
   int sellCount = CountPositionsByType(POSITION_TYPE_SELL);

   if(buyCount > 0)
   {
      FirstPositionPrice = GetFirstPositionPrice(POSITION_TYPE_BUY);
      BestPrice = FirstPositionPrice;
      BasketState = STATE_BUY_ACTIVE;
      DeleteAllPendingOrders();
      RecoveryActive = false;
      Print("🔵 BUY ACTIVATED @ ", DoubleToString(FirstPositionPrice, _Digits));
      return;
   }

   if(sellCount > 0)
   {
      FirstPositionPrice = GetFirstPositionPrice(POSITION_TYPE_SELL);
      BestPrice = FirstPositionPrice;
      BasketState = STATE_SELL_ACTIVE;
      DeleteAllPendingOrders();
      RecoveryActive = false;
      Print("🔴 SELL ACTIVATED @ ", DoubleToString(FirstPositionPrice, _Digits));
      return;
   }
}


//==================================================================
// MANAGE INITIAL POSITION
//==================================================================

void ManageInitialPosition()
{
   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);

   // =========================================
   // BUY ACTIVE - MONITOR FOR REVERSAL
   // =========================================
   if(BasketState == STATE_BUY_ACTIVE)
   {
      if(bid > BestPrice)
         BestPrice = bid;

      double drawdown = BestPrice - bid;

      // If basket loss >= recovery trigger
      if(basketStats.netProfit <= RecoveryTrigger && !RecoveryActive)
      {
         Print(
            "📉 REVERSAL DETECTED (BUY) - Drawdown: ",
            DoubleToString(drawdown, 2),
            " | Basket: ",
            DoubleToString(basketStats.netProfit, 2)
         );
         StartRecoverySell();
         return;
      }

      // Stop recovery if basket recovers to 0 or positive
      if(RecoveryActive && basketStats.netProfit >= 0)
      {
         Print("💚 BASKET RECOVERED - Closing recovery orders");
         CloseRecoveryOrders();
         RecoveryActive = false;
         return;
      }
   }

   // =========================================
   // SELL ACTIVE - MONITOR FOR REVERSAL
   // =========================================
   if(BasketState == STATE_SELL_ACTIVE)
   {
      if(ask < BestPrice)
         BestPrice = ask;

      double drawdown = ask - BestPrice;

      // If basket loss >= recovery trigger
      if(basketStats.netProfit <= RecoveryTrigger && !RecoveryActive)
      {
         Print(
            "📈 REVERSAL DETECTED (SELL) - Drawdown: ",
            DoubleToString(drawdown, 2),
            " | Basket: ",
            DoubleToString(basketStats.netProfit, 2)
         );
         StartRecoveryBuy();
         return;
      }

      // Stop recovery if basket recovers to 0 or positive
      if(RecoveryActive && basketStats.netProfit >= 0)
      {
         Print("💚 BASKET RECOVERED - Closing recovery orders");
         CloseRecoveryOrders();
         RecoveryActive = false;
         return;
      }
   }
}


//==================================================================
// START RECOVERY SELL
//==================================================================

void StartRecoverySell()
{
   RecoveryActive = true;
   BasketState = STATE_RECOVERY_SELL;
   RecoveryOrdersCount = 0;

   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   LastRecoveryPrice = NormalizePrice(bid);

   Print("🛡️ RECOVERY SELL INITIATED @ ", DoubleToString(LastRecoveryPrice, _Digits));

   OpenRecoverySell();
}


//==================================================================
// START RECOVERY BUY
//==================================================================

void StartRecoveryBuy()
{
   RecoveryActive = true;
   BasketState = STATE_RECOVERY_BUY;
   RecoveryOrdersCount = 0;

   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
   LastRecoveryPrice = NormalizePrice(ask);

   Print("🛡️ RECOVERY BUY INITIATED @ ", DoubleToString(LastRecoveryPrice, _Digits));

   OpenRecoveryBuy();
}


//==================================================================
// MANAGE RECOVERY
//==================================================================

void ManageRecovery()
{
   if(!RecoveryActive || RecoveryOrdersCount >= MaxRecoveryOrders)
      return;

   double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
   double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);

   if(BasketState == STATE_RECOVERY_SELL)
   {
      double nextPrice = LastRecoveryPrice - RecoveryGridStep;
      nextPrice = NormalizePrice(nextPrice);

      if(bid <= nextPrice)
         OpenRecoverySell();
   }

   if(BasketState == STATE_RECOVERY_BUY)
   {
      double nextPrice = LastRecoveryPrice + RecoveryGridStep;
      nextPrice = NormalizePrice(nextPrice);

      if(ask >= nextPrice)
         OpenRecoveryBuy();
   }
}


//==================================================================
// OPEN RECOVERY SELL
//==================================================================

void OpenRecoverySell()
{
   double lot = NormalizeLot(RecoveryLot);

   if(trade.Sell(lot, _Symbol, 0, 0, 0, "RECOVERY_SELL"))
   {
      double bid = SymbolInfoDouble(_Symbol, SYMBOL_BID);
      LastRecoveryPrice = NormalizePrice(bid);
      RecoveryOrdersCount++;

      Print(
         "   📊 Recovery SELL #", RecoveryOrdersCount,
         " @ ", DoubleToString(bid, _Digits),
         " | Lot: ", DoubleToString(lot, 2)
      );
   }
}


//==================================================================
// OPEN RECOVERY BUY
//==================================================================

void OpenRecoveryBuy()
{
   double lot = NormalizeLot(RecoveryLot);

   if(trade.Buy(lot, _Symbol, 0, 0, 0, "RECOVERY_BUY"))
   {
      double ask = SymbolInfoDouble(_Symbol, SYMBOL_ASK);
      LastRecoveryPrice = NormalizePrice(ask);
      RecoveryOrdersCount++;

      Print(
         "   📊 Recovery BUY #", RecoveryOrdersCount,
         " @ ", DoubleToString(ask, _Digits),
         " | Lot: ", DoubleToString(lot, 2)
      );
   }
}


//==================================================================
// CLOSE RECOVERY ORDERS ONLY
//==================================================================

void CloseRecoveryOrders()
{
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong ticket = PositionGetTicket(i);
      if(ticket == 0) continue;
      if(!PositionSelectByTicket(ticket)) continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
      if(PositionGetInteger(POSITION_MAGIC) != MagicNumber) continue;

      string comment = PositionGetString(POSITION_COMMENT);
      
      if(comment == "RECOVERY_BUY" || comment == "RECOVERY_SELL")
      {
         trade.PositionClose(ticket);
         Print("   Closed recovery: ", ticket);
         Sleep(100);
      }
   }
}


//==================================================================
// CLOSE ENTIRE BASKET
//==================================================================

void CloseEntireBasket(string reason = "MANUAL")
{
   Print("🔴 CLOSING ENTIRE BASKET - Reason: ", reason);
   Print("   Final Profit: ", DoubleToString(basketStats.netProfit, 2), " USD");

   // Delete pending
   DeleteAllPendingOrders();

   // Close all positions
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong ticket = PositionGetTicket(i);
      if(ticket == 0) continue;
      if(!PositionSelectByTicket(ticket)) continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
      if(PositionGetInteger(POSITION_MAGIC) != MagicNumber) continue;

      trade.PositionClose(ticket);
      Sleep(50);
   }

   // Reset
   BasketState = STATE_IDLE;
   FirstPositionPrice = 0;
   LastRecoveryPrice = 0;
   BestPrice = 0;
   RecoveryOrdersCount = 0;
   RecoveryActive = false;
   HedgeActive = false;
   LastBasketCloseTime = TimeCurrent();
}


//==================================================================
// DELETE ALL PENDING
//==================================================================

void DeleteAllPendingOrders()
{
   for(int i = OrdersTotal() - 1; i >= 0; i--)
   {
      ulong ticket = OrderGetTicket(i);
      if(ticket == 0) continue;
      if(!OrderSelect(ticket)) continue;
      if(OrderGetString(ORDER_SYMBOL) != _Symbol) continue;
      if(OrderGetInteger(ORDER_MAGIC) != MagicNumber) continue;

      trade.OrderDelete(ticket);
      Sleep(50);
   }
}


//==================================================================
// COUNT FUNCTIONS
//==================================================================

int CountMyPositions()
{
   int count = 0;
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong ticket = PositionGetTicket(i);
      if(ticket == 0) continue;
      if(!PositionSelectByTicket(ticket)) continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
      if(PositionGetInteger(POSITION_MAGIC) != MagicNumber) continue;
      count++;
   }
   return count;
}

int CountMyPendingOrders()
{
   int count = 0;
   for(int i = OrdersTotal() - 1; i >= 0; i--)
   {
      ulong ticket = OrderGetTicket(i);
      if(ticket == 0) continue;
      if(!OrderSelect(ticket)) continue;
      if(OrderGetString(ORDER_SYMBOL) != _Symbol) continue;
      if(OrderGetInteger(ORDER_MAGIC) != MagicNumber) continue;
      count++;
   }
   return count;
}

int CountPositionsByType(ENUM_POSITION_TYPE type)
{
   int count = 0;
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong ticket = PositionGetTicket(i);
      if(ticket == 0) continue;
      if(!PositionSelectByTicket(ticket)) continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
      if(PositionGetInteger(POSITION_MAGIC) != MagicNumber) continue;
      if(PositionGetInteger(POSITION_TYPE) == type) count++;
   }
   return count;
}

double GetFirstPositionPrice(ENUM_POSITION_TYPE type)
{
   datetime oldestTime = LONG_MAX;
   double price = 0;

   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong ticket = PositionGetTicket(i);
      if(ticket == 0) continue;
      if(!PositionSelectByTicket(ticket)) continue;
      if(PositionGetString(POSITION_SYMBOL) != _Symbol) continue;
      if(PositionGetInteger(POSITION_MAGIC) != MagicNumber) continue;
      if(PositionGetInteger(POSITION_TYPE) != type) continue;

      datetime time = (datetime)PositionGetInteger(POSITION_TIME);
      if(time < oldestTime)
      {
         oldestTime = time;
         price = PositionGetDouble(POSITION_PRICE_OPEN);
      }
   }
   return price;
}


//==================================================================
// UTILITY
//==================================================================

double NormalizePrice(double price)
{
   return NormalizeDouble(price, _Digits);
}

double NormalizeLot(double lot)
{
   double minLot = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MIN);
   double maxLot = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_MAX);
   double stepLot = SymbolInfoDouble(_Symbol, SYMBOL_VOLUME_STEP);

   lot = MathMax(lot, minLot);
   lot = MathMin(lot, maxLot);
   lot = MathFloor(lot / stepLot) * stepLot;

   return NormalizeDouble(lot, 2);
}

input bool EnableLogging = true;

//+------------------------------------------------------------------+
