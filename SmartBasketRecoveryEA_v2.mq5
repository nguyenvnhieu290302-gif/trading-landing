//+------------------------------------------------------------------+
//|        SMART BASKET RECOVERY EA - OPTIMIZED v2.0                |
//|        MT5 - XAUUSD                                              |
//|                                                                  |
//|  IMPROVEMENTS:                                                   |
//|  ✓ Improved order management system                              |
//|  ✓ Strict profit/loss management                                 |
//|  ✓ Risk parameters clearly defined                               |
//|  ✓ Hedge strategy with limits                                    |
//|  ✓ Time-based exit mechanism                                     |
//|  ✓ Logging & monitoring                                          |
//+------------------------------------------------------------------+

#include <Trade\Trade.mqh>
#include <Trade\SymbolInfo.mqh>
#include <Trade\PositionInfo.mqh>

// ============ PARAMETERS ============
input double   RiskPercentage     = 1.0;        // Risk % per trade
input double   LotSize            = 0.1;        // Fixed lot size (override risk %)
input double   MainOrderSpacing   = 0.30;       // Distance between main orders (in price)
input double   MainOrderTP        = 5.0;        // TP per main order (USD)
input double   BasketNegativeLimit= -10.0;      // Total loss limit for basket (USD)
input double   HedgeNegativeLimit = -5.0;       // Trigger hedge when basket reaches this (USD)
input int      MaxMainOrders      = 3;          // Maximum main orders
input int      MaxHedges          = 1;          // Maximum hedge orders
input int      TradeTimeoutHours  = 24;         // Auto-close after X hours
input double   SpreadAlertLevel   = 1.0;        // Alert if spread > this value (USD)
input bool     EnableLogging      = true;       // Enable file logging

// ============ GLOBAL VARIABLES ============
CTrade trade;
CPositionInfo posInfo;
CSymbolInfo symInfo;

struct OrderData {
    ulong ticketNumber;
    double entryPrice;
    double quantity;
    int orderType;        // 0=MAIN, 1=HEDGE
    datetime openTime;
    bool isActive;
    double profitTarget;
};

OrderData mainOrders[3];
OrderData hedgeOrder;
int mainOrderCount = 0;
double basketProfit = 0.0;
datetime basketStartTime = 0;

// ============ INITIALIZATION ============
int OnInit() {
    Print("[INIT] Smart Basket Recovery EA v2.0 Starting...");
    
    // Validate symbol
    if (!symInfo.Name(_Symbol)) {
        Alert("Invalid symbol: " + _Symbol);
        return INIT_FAILED;
    }
    
    // Initialize array
    for (int i = 0; i < 3; i++) {
        mainOrders[i].isActive = false;
        mainOrders[i].ticketNumber = 0;
    }
    hedgeOrder.isActive = false;
    
    LogMessage("EA Initialized - Symbol: " + _Symbol + " | Timeframe: " + IntegerToString(Period()));
    
    return INIT_SUCCEEDED;
}

// ============ MAIN LOGIC ============
void OnTick() {
    static datetime lastOrderTime = 0;
    
    // Update symbol info
    if (!symInfo.RefreshRates()) {
        return;
    }
    
    // Alert if spread is too wide
    double currentSpread = symInfo.Ask() - symInfo.Bid();
    if (currentSpread > SpreadAlertLevel) {
        LogMessage("⚠️ WARNING: Wide Spread = " + DoubleToString(currentSpread, 2) + " USD");
    }
    
    // Update basket status
    UpdateBasketStatus();
    
    // Check basket profit/loss conditions
    if (basketProfit >= 0) {
        CheckCloseMainOrders();  // Basket profitable: close main orders
    } else if (basketProfit <= HedgeNegativeLimit && hedgeOrder.isActive == false) {
        OpenHedgeOrder();         // Basket negative: open 1 hedge
    }
    
    // Check total loss limit
    if (basketProfit <= BasketNegativeLimit) {
        CloseAllOrders("TOTAL LOSS LIMIT REACHED");
        return;
    }
    
    // Check time-based exit
    if (basketStartTime > 0) {
        datetime currentTime = TimeCurrent();
        if ((currentTime - basketStartTime) > TradeTimeoutHours * 3600) {
            CloseAllOrders("TIME LIMIT EXCEEDED");
            return;
        }
    }
    
    // Check hedge closure condition
    if (hedgeOrder.isActive && basketProfit >= 0) {
        CloseAllOrders("HEDGE TRIGGERED + BASKET RECOVERED");
        return;
    }
    
    // Create initial BUY/SELL stop orders (only once)
    if (mainOrderCount == 0 && (TimeCurrent() - lastOrderTime) > 300) { // 5 min minimum
        CreateInitialStopOrders();
        lastOrderTime = TimeCurrent();
    }
}

// ============ BASKET STATUS UPDATE ============
void UpdateBasketStatus() {
    basketProfit = 0.0;
    int activeOrderCount = 0;
    
    // Calculate profit from all positions
    if (PositionsTotal() > 0) {
        for (int i = 0; i < PositionsTotal(); i++) {
            if (posInfo.SelectByIndex(i)) {
                if (posInfo.Symbol() == _Symbol) {
                    basketProfit += posInfo.Profit() + posInfo.Commission() + posInfo.Swap();
                    if (posInfo.Commission() != 0) activeOrderCount++;
                }
            }
        }
    }
    
    // Set basket start time if this is the first order
    if (basketStartTime == 0 && activeOrderCount > 0) {
        basketStartTime = TimeCurrent();
    }
    
    if (EnableLogging) {
        LogMessage("📊 Basket Status - Profit: " + DoubleToString(basketProfit, 2) + 
                   " USD | Active Orders: " + IntegerToString(activeOrderCount));
    }
}

// ============ CREATE INITIAL STOP ORDERS ============
void CreateInitialStopOrders() {
    if (mainOrderCount >= MaxMainOrders) return;
    
    double currentPrice = symInfo.Ask();
    double buyStopPrice = currentPrice + (MainOrderSpacing * symInfo.Point());
    double sellStopPrice = currentPrice - (MainOrderSpacing * symInfo.Point());
    
    LogMessage("📈 Creating initial BUY STOP @ " + DoubleToString(buyStopPrice, symInfo.Digits()));
    LogMessage("📉 Creating initial SELL STOP @ " + DoubleToString(sellStopPrice, symInfo.Digits()));
    
    // Create BUY STOP order
    if (trade.BuyStop(LotSize, buyStopPrice, _Symbol, 0, 0)) {
        mainOrders[mainOrderCount].ticketNumber = trade.ResultOrder();
        mainOrders[mainOrderCount].entryPrice = buyStopPrice;
        mainOrders[mainOrderCount].orderType = 0; // MAIN
        mainOrders[mainOrderCount].profitTarget = MainOrderTP;
        mainOrders[mainOrderCount].isActive = true;
        mainOrderCount++;
        LogMessage("✅ BUY STOP created - Ticket: " + IntegerToString(trade.ResultOrder()));
    } else {
        LogMessage("❌ Failed to create BUY STOP: " + trade.ResultRetcodeDescription());
    }
    
    // Create SELL STOP order
    if (trade.SellStop(LotSize, sellStopPrice, _Symbol, 0, 0)) {
        mainOrders[mainOrderCount].ticketNumber = trade.ResultOrder();
        mainOrders[mainOrderCount].entryPrice = sellStopPrice;
        mainOrders[mainOrderCount].orderType = 0; // MAIN
        mainOrders[mainOrderCount].profitTarget = MainOrderTP;
        mainOrders[mainOrderCount].isActive = true;
        mainOrderCount++;
        LogMessage("✅ SELL STOP created - Ticket: " + IntegerToString(trade.ResultOrder()));
    } else {
        LogMessage("❌ Failed to create SELL STOP: " + trade.ResultRetcodeDescription());
    }
}

// ============ HEDGE ORDER MANAGEMENT ============
void OpenHedgeOrder() {
    if (hedgeOrder.isActive || mainOrderCount == 0) return;
    
    // Determine hedge direction (opposite to main order direction)
    double currentPrice = symInfo.Ask();
    int hedgeType = -1; // Will determine based on main order direction
    
    // Find direction of first active main order
    for (int i = 0; i < mainOrderCount; i++) {
        if (mainOrders[i].isActive) {
            if (mainOrders[i].entryPrice > currentPrice) {
                hedgeType = 1; // Main is BUY, so hedge is SELL
            } else {
                hedgeType = 0; // Main is SELL, so hedge is BUY
            }
            break;
        }
    }
    
    if (hedgeType == -1) return;
    
    double hedgeLotSize = LotSize * 0.5; // Hedge with 50% size
    
    if (hedgeType == 1) {
        LogMessage("🛡️ Opening SELL HEDGE @ " + DoubleToString(currentPrice, symInfo.Digits()));
        if (trade.Sell(hedgeLotSize, _Symbol, currentPrice)) {
            hedgeOrder.ticketNumber = trade.ResultOrder();
            hedgeOrder.entryPrice = currentPrice;
            hedgeOrder.orderType = 1; // HEDGE
            hedgeOrder.openTime = TimeCurrent();
            hedgeOrder.isActive = true;
            LogMessage("✅ SELL HEDGE opened - Ticket: " + IntegerToString(trade.ResultOrder()));
        }
    } else {
        LogMessage("🛡️ Opening BUY HEDGE @ " + DoubleToString(currentPrice, symInfo.Digits()));
        if (trade.Buy(hedgeLotSize, _Symbol, currentPrice)) {
            hedgeOrder.ticketNumber = trade.ResultOrder();
            hedgeOrder.entryPrice = currentPrice;
            hedgeOrder.orderType = 1; // HEDGE
            hedgeOrder.openTime = TimeCurrent();
            hedgeOrder.isActive = true;
            LogMessage("✅ BUY HEDGE opened - Ticket: " + IntegerToString(trade.ResultOrder()));
        }
    }
}

// ============ CLOSE MAIN ORDERS (WHEN BASKET PROFITABLE) ============
void CheckCloseMainOrders() {
    for (int i = 0; i < PositionsTotal(); i++) {
        if (posInfo.SelectByIndex(i)) {
            if (posInfo.Symbol() == _Symbol && posInfo.Type() != 1) { // Not hedge
                double posProfit = posInfo.Profit();
                if (posProfit >= MainOrderTP) {
                    LogMessage("💰 Closing profitable main order - Profit: " + DoubleToString(posProfit, 2) + " USD");
                    trade.PositionClose(posInfo.Ticket());
                }
            }
        }
    }
}

// ============ CLOSE ALL ORDERS ============
void CloseAllOrders(string reason = "") {
    LogMessage("🔴 CLOSING ALL ORDERS - Reason: " + reason);
    LogMessage("📊 Final Basket Profit: " + DoubleToString(basketProfit, 2) + " USD");
    
    while (PositionsTotal() > 0) {
        if (posInfo.SelectByIndex(0)) {
            if (posInfo.Symbol() == _Symbol) {
                trade.PositionClose(posInfo.Ticket());
                Sleep(100);
            }
        }
    }
    
    basketStartTime = 0;
    mainOrderCount = 0;
    hedgeOrder.isActive = false;
}

// ============ LOGGING FUNCTION ============
void LogMessage(string message) {
    string timestamp = TimeToString(TimeCurrent(), TIME_DATE | TIME_SECONDS);
    string fullMessage = "[" + timestamp + "] " + message;
    
    Print(fullMessage);
    
    if (EnableLogging) {
        int fileHandle = FileOpen("SmartBasket_EA_Log.txt", FILE_READ | FILE_WRITE | FILE_TXT);
        if (fileHandle != INVALID_HANDLE) {
            FileSeek(fileHandle, 0, SEEK_END);
            FileWrite(fileHandle, fullMessage);
            FileClose(fileHandle);
        }
    }
}

// ============ DEINITIALIZATION ============
void OnDeinit(const int reason) {
    string reasonText = "";
    switch (reason) {
        case REASON_ACCOUNT: reasonText = "Account was changed"; break;
        case REASON_CHARTCHANGE: reasonText = "Chart was changed"; break;
        case REASON_CHARTCLOSE: reasonText = "Chart was closed"; break;
        case REASON_PARAMETERS: reasonText = "Parameters were changed"; break;
        case REASON_RECOMPILE: reasonText = "EA was recompiled"; break;
        case REASON_REMOVE: reasonText = "EA was removed"; break;
        case REASON_TEMPLATE: reasonText = "Template was changed"; break;
        default: reasonText = "Unknown reason"; break;
    }
    
    LogMessage("⛔ EA Stopping - Reason: " + reasonText);
    CloseAllOrders("EA Stopped");
}
