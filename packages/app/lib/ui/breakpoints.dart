/// A-group breakpoint contract (fixed signature — B/C groups import this
/// file and must use exactly these two symbols; do not extend this API).
const double kWideBreakpoint = 600.0;

/// Wide layout when the window is landscape (wider than tall) or at least
/// [kWideBreakpoint] logical pixels wide.
bool isWideLayout(double width, double height) =>
    width > height || width >= kWideBreakpoint;
