//! Norsa utility CSS generator — Tailwind-style feature set.
//!
//! Supported (summary):
//!   * Variants: sm/md/lg/xl/2xl, max-*, dark, motion-safe/reduce, print, portrait/landscape,
//!     hover/focus/active/disabled/checked/first/last/odd/even/..., before/after/placeholder/
//!     selection/marker/file, group-*/peer-* states. Variants stack: `md:dark:hover:bg-red-500`.
//!   * Modifiers: important (`!p-4` or `p-4!`), negative values (`-mt-2`), arbitrary values
//!     (`w-[300px]`, `bg-[#fa0]`, `grid-cols-[1fr_2fr]`), arbitrary properties (`[mask-type:alpha]`),
//!     CSS variable shorthand (`w-(--sidebar)`), color opacity (`bg-red-500/50`, `bg-blue-500/[.3]`).
//!   * Utilities: layout, flex, grid, spacing, sizing, typography, colors (full palette),
//!     backgrounds + gradients, borders, radius, shadows, ring, outline, divide, space-x/y,
//!     opacity, filters, backdrop filters, transforms, transitions, animations, and more.
//!
//! Enable in `src/layout.css` with:
//!     @import "norsa-tw";            (preflight + utilities)
//!     @import "norsa-tw/preflight";  (preflight only)

const std = @import("std");
const Allocator = std.mem.Allocator;
const Pair = [2][]const u8;

const Util = struct {
    decls: []const u8,
    /// Appended to the selector (e.g. child combinators for space-x / divide-x).
    suffix: []const u8 = "",
    /// Alternate selector suffix for transparent Norsa conditional wrappers.
    alternate_suffix: []const u8 = "",
    /// Ordering inside the same variant bucket (gradient from < via < to).
    rank: u8 = 0,
    /// Extra global rules (e.g. @keyframes), emitted once.
    extra: []const u8 = "",
};

// ───────────────────────────── static tables ─────────────────────────────

const tr_timing = "transition-timing-function:cubic-bezier(0.4,0,0.2,1);transition-duration:150ms;";

const fixed_utilities = [_]Pair{
    // display
    .{ "block", "display:block;" },
    .{ "inline-block", "display:inline-block;" },
    .{ "inline", "display:inline;" },
    .{ "flex", "display:flex;" },
    .{ "inline-flex", "display:inline-flex;" },
    .{ "grid", "display:grid;" },
    .{ "inline-grid", "display:inline-grid;" },
    .{ "hidden", "display:none;" },
    .{ "contents", "display:contents;" },
    .{ "flow-root", "display:flow-root;" },
    .{ "table", "display:table;" },
    .{ "table-row", "display:table-row;" },
    .{ "table-cell", "display:table-cell;" },
    .{ "table-caption", "display:table-caption;" },
    .{ "table-column", "display:table-column;" },
    .{ "table-row-group", "display:table-row-group;" },
    .{ "table-header-group", "display:table-header-group;" },
    .{ "table-footer-group", "display:table-footer-group;" },
    .{ "list-item", "display:list-item;" },
    .{ "table-auto", "table-layout:auto;" },
    .{ "table-fixed", "table-layout:fixed;" },
    .{ "border-collapse", "border-collapse:collapse;" },
    .{ "border-separate", "border-collapse:separate;" },
    // position / visibility / float / box
    .{ "static", "position:static;" },
    .{ "fixed", "position:fixed;" },
    .{ "absolute", "position:absolute;" },
    .{ "relative", "position:relative;" },
    .{ "sticky", "position:sticky;" },
    .{ "visible", "visibility:visible;" },
    .{ "invisible", "visibility:hidden;" },
    .{ "collapse", "visibility:collapse;" },
    .{ "float-left", "float:left;" },
    .{ "float-right", "float:right;" },
    .{ "float-none", "float:none;" },
    .{ "clear-left", "clear:left;" },
    .{ "clear-right", "clear:right;" },
    .{ "clear-both", "clear:both;" },
    .{ "clear-none", "clear:none;" },
    .{ "isolate", "isolation:isolate;" },
    .{ "isolation-auto", "isolation:auto;" },
    .{ "box-border", "box-sizing:border-box;" },
    .{ "box-content", "box-sizing:content-box;" },
    .{ "aspect-auto", "aspect-ratio:auto;" },
    .{ "aspect-square", "aspect-ratio:1/1;" },
    .{ "aspect-video", "aspect-ratio:16/9;" },
    // overflow / overscroll
    .{ "overflow-hidden", "overflow:hidden;" },
    .{ "overflow-auto", "overflow:auto;" },
    .{ "overflow-scroll", "overflow:scroll;" },
    .{ "overflow-visible", "overflow:visible;" },
    .{ "overflow-clip", "overflow:clip;" },
    .{ "overflow-x-hidden", "overflow-x:hidden;" },
    .{ "overflow-x-auto", "overflow-x:auto;" },
    .{ "overflow-x-scroll", "overflow-x:scroll;" },
    .{ "overflow-x-visible", "overflow-x:visible;" },
    .{ "overflow-y-hidden", "overflow-y:hidden;" },
    .{ "overflow-y-auto", "overflow-y:auto;" },
    .{ "overflow-y-scroll", "overflow-y:scroll;" },
    .{ "overflow-y-visible", "overflow-y:visible;" },
    .{ "overscroll-auto", "overscroll-behavior:auto;" },
    .{ "overscroll-contain", "overscroll-behavior:contain;" },
    .{ "overscroll-none", "overscroll-behavior:none;" },
    .{ "scroll-auto", "scroll-behavior:auto;" },
    .{ "scroll-smooth", "scroll-behavior:smooth;" },
    .{ "snap-x", "scroll-snap-type:x mandatory;" },
    .{ "snap-y", "scroll-snap-type:y mandatory;" },
    .{ "snap-both", "scroll-snap-type:both mandatory;" },
    .{ "snap-none", "scroll-snap-type:none;" },
    .{ "snap-start", "scroll-snap-align:start;" },
    .{ "snap-center", "scroll-snap-align:center;" },
    .{ "snap-end", "scroll-snap-align:end;" },
    // object
    .{ "object-contain", "object-fit:contain;" },
    .{ "object-cover", "object-fit:cover;" },
    .{ "object-fill", "object-fit:fill;" },
    .{ "object-none", "object-fit:none;" },
    .{ "object-scale-down", "object-fit:scale-down;" },
    .{ "object-center", "object-position:center;" },
    .{ "object-top", "object-position:top;" },
    .{ "object-bottom", "object-position:bottom;" },
    .{ "object-left", "object-position:left;" },
    .{ "object-right", "object-position:right;" },
    // flex
    .{ "flex-row", "flex-direction:row;" },
    .{ "flex-row-reverse", "flex-direction:row-reverse;" },
    .{ "flex-col", "flex-direction:column;" },
    .{ "flex-col-reverse", "flex-direction:column-reverse;" },
    .{ "flex-wrap", "flex-wrap:wrap;" },
    .{ "flex-wrap-reverse", "flex-wrap:wrap-reverse;" },
    .{ "flex-nowrap", "flex-wrap:nowrap;" },
    .{ "flex-1", "flex:1 1 0%;" },
    .{ "flex-auto", "flex:1 1 auto;" },
    .{ "flex-initial", "flex:0 1 auto;" },
    .{ "flex-none", "flex:none;" },
    .{ "grow", "flex-grow:1;" },
    .{ "grow-0", "flex-grow:0;" },
    .{ "shrink", "flex-shrink:1;" },
    .{ "shrink-0", "flex-shrink:0;" },
    .{ "flex-grow", "flex-grow:1;" },
    .{ "flex-grow-0", "flex-grow:0;" },
    .{ "flex-shrink", "flex-shrink:1;" },
    .{ "flex-shrink-0", "flex-shrink:0;" },
    .{ "order-first", "order:-9999;" },
    .{ "order-last", "order:9999;" },
    .{ "order-none", "order:0;" },
    // alignment
    .{ "items-start", "align-items:flex-start;" },
    .{ "items-center", "align-items:center;" },
    .{ "items-end", "align-items:flex-end;" },
    .{ "items-baseline", "align-items:baseline;" },
    .{ "items-stretch", "align-items:stretch;" },
    .{ "justify-start", "justify-content:flex-start;" },
    .{ "justify-center", "justify-content:center;" },
    .{ "justify-end", "justify-content:flex-end;" },
    .{ "justify-between", "justify-content:space-between;" },
    .{ "justify-around", "justify-content:space-around;" },
    .{ "justify-evenly", "justify-content:space-evenly;" },
    .{ "justify-stretch", "justify-content:stretch;" },
    .{ "justify-items-start", "justify-items:start;" },
    .{ "justify-items-center", "justify-items:center;" },
    .{ "justify-items-end", "justify-items:end;" },
    .{ "justify-items-stretch", "justify-items:stretch;" },
    .{ "justify-self-auto", "justify-self:auto;" },
    .{ "justify-self-start", "justify-self:start;" },
    .{ "justify-self-center", "justify-self:center;" },
    .{ "justify-self-end", "justify-self:end;" },
    .{ "justify-self-stretch", "justify-self:stretch;" },
    .{ "self-auto", "align-self:auto;" },
    .{ "self-start", "align-self:flex-start;" },
    .{ "self-center", "align-self:center;" },
    .{ "self-end", "align-self:flex-end;" },
    .{ "self-stretch", "align-self:stretch;" },
    .{ "self-baseline", "align-self:baseline;" },
    .{ "content-start", "align-content:flex-start;" },
    .{ "content-center", "align-content:center;" },
    .{ "content-end", "align-content:flex-end;" },
    .{ "content-between", "align-content:space-between;" },
    .{ "content-around", "align-content:space-around;" },
    .{ "content-evenly", "align-content:space-evenly;" },
    .{ "place-content-center", "place-content:center;" },
    .{ "place-content-start", "place-content:start;" },
    .{ "place-content-end", "place-content:end;" },
    .{ "place-content-between", "place-content:space-between;" },
    .{ "place-items-center", "place-items:center;" },
    .{ "place-items-start", "place-items:start;" },
    .{ "place-items-end", "place-items:end;" },
    .{ "place-items-stretch", "place-items:stretch;" },
    .{ "place-self-center", "place-self:center;" },
    .{ "place-self-start", "place-self:start;" },
    .{ "place-self-end", "place-self:end;" },
    // grid
    .{ "grid-flow-row", "grid-auto-flow:row;" },
    .{ "grid-flow-col", "grid-auto-flow:column;" },
    .{ "grid-flow-dense", "grid-auto-flow:dense;" },
    .{ "grid-flow-row-dense", "grid-auto-flow:row dense;" },
    .{ "grid-flow-col-dense", "grid-auto-flow:column dense;" },
    .{ "col-auto", "grid-column:auto;" },
    .{ "row-auto", "grid-row:auto;" },
    .{ "auto-cols-auto", "grid-auto-columns:auto;" },
    .{ "auto-cols-min", "grid-auto-columns:min-content;" },
    .{ "auto-cols-max", "grid-auto-columns:max-content;" },
    .{ "auto-cols-fr", "grid-auto-columns:minmax(0,1fr);" },
    .{ "auto-rows-auto", "grid-auto-rows:auto;" },
    .{ "auto-rows-min", "grid-auto-rows:min-content;" },
    .{ "auto-rows-max", "grid-auto-rows:max-content;" },
    .{ "auto-rows-fr", "grid-auto-rows:minmax(0,1fr);" },
    // typography
    .{ "text-xs", "font-size:0.75rem;line-height:1rem;" },
    .{ "text-sm", "font-size:0.875rem;line-height:1.25rem;" },
    .{ "text-base", "font-size:1rem;line-height:1.5rem;" },
    .{ "text-lg", "font-size:1.125rem;line-height:1.75rem;" },
    .{ "text-xl", "font-size:1.25rem;line-height:1.75rem;" },
    .{ "text-2xl", "font-size:1.5rem;line-height:2rem;" },
    .{ "text-3xl", "font-size:1.875rem;line-height:2.25rem;" },
    .{ "text-4xl", "font-size:2.25rem;line-height:2.5rem;" },
    .{ "text-5xl", "font-size:3rem;line-height:1;" },
    .{ "text-6xl", "font-size:3.75rem;line-height:1;" },
    .{ "text-7xl", "font-size:4.5rem;line-height:1;" },
    .{ "text-8xl", "font-size:6rem;line-height:1;" },
    .{ "text-9xl", "font-size:8rem;line-height:1;" },
    .{ "text-left", "text-align:left;" },
    .{ "text-center", "text-align:center;" },
    .{ "text-right", "text-align:right;" },
    .{ "text-justify", "text-align:justify;" },
    .{ "text-start", "text-align:start;" },
    .{ "text-end", "text-align:end;" },
    .{ "text-ellipsis", "text-overflow:ellipsis;" },
    .{ "text-clip", "text-overflow:clip;" },
    .{ "text-wrap", "text-wrap:wrap;" },
    .{ "text-nowrap", "text-wrap:nowrap;" },
    .{ "text-balance", "text-wrap:balance;" },
    .{ "text-pretty", "text-wrap:pretty;" },
    .{ "truncate", "overflow:hidden;text-overflow:ellipsis;white-space:nowrap;" },
    .{ "line-clamp-none", "overflow:visible;display:block;-webkit-line-clamp:unset;" },
    .{ "font-thin", "font-weight:100;" },
    .{ "font-extralight", "font-weight:200;" },
    .{ "font-light", "font-weight:300;" },
    .{ "font-normal", "font-weight:400;" },
    .{ "font-medium", "font-weight:500;" },
    .{ "font-semibold", "font-weight:600;" },
    .{ "font-bold", "font-weight:700;" },
    .{ "font-extrabold", "font-weight:800;" },
    .{ "font-black", "font-weight:900;" },
    .{ "font-sans", "font-family:ui-sans-serif,system-ui,-apple-system,\"Segoe UI\",Roboto,sans-serif;" },
    .{ "font-serif", "font-family:ui-serif,Georgia,Cambria,\"Times New Roman\",Times,serif;" },
    .{ "font-mono", "font-family:ui-monospace,SFMono-Regular,Menlo,Monaco,Consolas,\"Liberation Mono\",\"Courier New\",monospace;" },
    .{ "italic", "font-style:italic;" },
    .{ "not-italic", "font-style:normal;" },
    .{ "antialiased", "-webkit-font-smoothing:antialiased;-moz-osx-font-smoothing:grayscale;" },
    .{ "subpixel-antialiased", "-webkit-font-smoothing:auto;-moz-osx-font-smoothing:auto;" },
    .{ "normal-nums", "font-variant-numeric:normal;" },
    .{ "ordinal", "font-variant-numeric:ordinal;" },
    .{ "slashed-zero", "font-variant-numeric:slashed-zero;" },
    .{ "lining-nums", "font-variant-numeric:lining-nums;" },
    .{ "oldstyle-nums", "font-variant-numeric:oldstyle-nums;" },
    .{ "proportional-nums", "font-variant-numeric:proportional-nums;" },
    .{ "tabular-nums", "font-variant-numeric:tabular-nums;" },
    .{ "uppercase", "text-transform:uppercase;" },
    .{ "lowercase", "text-transform:lowercase;" },
    .{ "capitalize", "text-transform:capitalize;" },
    .{ "normal-case", "text-transform:none;" },
    .{ "underline", "text-decoration-line:underline;" },
    .{ "overline", "text-decoration-line:overline;" },
    .{ "line-through", "text-decoration-line:line-through;" },
    .{ "no-underline", "text-decoration-line:none;" },
    .{ "decoration-solid", "text-decoration-style:solid;" },
    .{ "decoration-double", "text-decoration-style:double;" },
    .{ "decoration-dotted", "text-decoration-style:dotted;" },
    .{ "decoration-dashed", "text-decoration-style:dashed;" },
    .{ "decoration-wavy", "text-decoration-style:wavy;" },
    .{ "decoration-auto", "text-decoration-thickness:auto;" },
    .{ "decoration-from-font", "text-decoration-thickness:from-font;" },
    .{ "underline-offset-auto", "text-underline-offset:auto;" },
    .{ "leading-none", "line-height:1;" },
    .{ "leading-tight", "line-height:1.25;" },
    .{ "leading-snug", "line-height:1.375;" },
    .{ "leading-normal", "line-height:1.5;" },
    .{ "leading-relaxed", "line-height:1.625;" },
    .{ "leading-loose", "line-height:2;" },
    .{ "tracking-tighter", "letter-spacing:-0.05em;" },
    .{ "tracking-tight", "letter-spacing:-0.025em;" },
    .{ "tracking-normal", "letter-spacing:0em;" },
    .{ "tracking-wide", "letter-spacing:0.025em;" },
    .{ "tracking-wider", "letter-spacing:0.05em;" },
    .{ "tracking-widest", "letter-spacing:0.1em;" },
    .{ "whitespace-normal", "white-space:normal;" },
    .{ "whitespace-nowrap", "white-space:nowrap;" },
    .{ "whitespace-pre", "white-space:pre;" },
    .{ "whitespace-pre-line", "white-space:pre-line;" },
    .{ "whitespace-pre-wrap", "white-space:pre-wrap;" },
    .{ "whitespace-break-spaces", "white-space:break-spaces;" },
    .{ "break-normal", "overflow-wrap:normal;word-break:normal;" },
    .{ "break-words", "overflow-wrap:break-word;" },
    .{ "break-all", "word-break:break-all;" },
    .{ "break-keep", "word-break:keep-all;" },
    .{ "hyphens-none", "hyphens:none;" },
    .{ "hyphens-manual", "hyphens:manual;" },
    .{ "hyphens-auto", "hyphens:auto;" },
    .{ "list-none", "list-style-type:none;" },
    .{ "list-disc", "list-style-type:disc;" },
    .{ "list-decimal", "list-style-type:decimal;" },
    .{ "list-inside", "list-style-position:inside;" },
    .{ "list-outside", "list-style-position:outside;" },
    .{ "align-baseline", "vertical-align:baseline;" },
    .{ "align-top", "vertical-align:top;" },
    .{ "align-middle", "vertical-align:middle;" },
    .{ "align-bottom", "vertical-align:bottom;" },
    .{ "align-text-top", "vertical-align:text-top;" },
    .{ "align-text-bottom", "vertical-align:text-bottom;" },
    .{ "align-sub", "vertical-align:sub;" },
    .{ "align-super", "vertical-align:super;" },
    // backgrounds
    .{ "bg-transparent", "background-color:transparent;" },
    .{ "bg-white", "background-color:#ffffff;" },
    .{ "bg-black", "background-color:#000000;" },
    .{ "bg-none", "background-image:none;" },
    .{ "bg-auto", "background-size:auto;" },
    .{ "bg-cover", "background-size:cover;" },
    .{ "bg-contain", "background-size:contain;" },
    .{ "bg-fixed", "background-attachment:fixed;" },
    .{ "bg-local", "background-attachment:local;" },
    .{ "bg-scroll", "background-attachment:scroll;" },
    .{ "bg-center", "background-position:center;" },
    .{ "bg-top", "background-position:top;" },
    .{ "bg-bottom", "background-position:bottom;" },
    .{ "bg-left", "background-position:left;" },
    .{ "bg-right", "background-position:right;" },
    .{ "bg-repeat", "background-repeat:repeat;" },
    .{ "bg-no-repeat", "background-repeat:no-repeat;" },
    .{ "bg-repeat-x", "background-repeat:repeat-x;" },
    .{ "bg-repeat-y", "background-repeat:repeat-y;" },
    .{ "bg-clip-border", "background-clip:border-box;" },
    .{ "bg-clip-padding", "background-clip:padding-box;" },
    .{ "bg-clip-content", "background-clip:content-box;" },
    .{ "bg-clip-text", "-webkit-background-clip:text;background-clip:text;" },
    .{ "bg-gradient-to-t", "background-image:linear-gradient(to top,var(--tw-gradient-stops));" },
    .{ "bg-gradient-to-tr", "background-image:linear-gradient(to top right,var(--tw-gradient-stops));" },
    .{ "bg-gradient-to-r", "background-image:linear-gradient(to right,var(--tw-gradient-stops));" },
    .{ "bg-gradient-to-br", "background-image:linear-gradient(to bottom right,var(--tw-gradient-stops));" },
    .{ "bg-gradient-to-b", "background-image:linear-gradient(to bottom,var(--tw-gradient-stops));" },
    .{ "bg-gradient-to-bl", "background-image:linear-gradient(to bottom left,var(--tw-gradient-stops));" },
    .{ "bg-gradient-to-l", "background-image:linear-gradient(to left,var(--tw-gradient-stops));" },
    .{ "bg-gradient-to-tl", "background-image:linear-gradient(to top left,var(--tw-gradient-stops));" },
    .{ "bg-linear-to-t", "background-image:linear-gradient(to top in oklab,var(--tw-gradient-stops));" },
    .{ "bg-linear-to-tr", "background-image:linear-gradient(to top right in oklab,var(--tw-gradient-stops));" },
    .{ "bg-linear-to-r", "background-image:linear-gradient(to right in oklab,var(--tw-gradient-stops));" },
    .{ "bg-linear-to-br", "background-image:linear-gradient(to bottom right in oklab,var(--tw-gradient-stops));" },
    .{ "bg-linear-to-b", "background-image:linear-gradient(to bottom in oklab,var(--tw-gradient-stops));" },
    .{ "bg-linear-to-bl", "background-image:linear-gradient(to bottom left in oklab,var(--tw-gradient-stops));" },
    .{ "bg-linear-to-l", "background-image:linear-gradient(to left in oklab,var(--tw-gradient-stops));" },
    .{ "bg-linear-to-tl", "background-image:linear-gradient(to top left in oklab,var(--tw-gradient-stops));" },
    // colors with keywords
    .{ "text-white", "color:#ffffff;" },
    .{ "text-black", "color:#000000;" },
    .{ "fill-none", "fill:none;" },
    .{ "stroke-none", "stroke:none;" },
    // borders / radius
    .{ "border-solid", "border-style:solid;" },
    .{ "border-dashed", "border-style:dashed;" },
    .{ "border-dotted", "border-style:dotted;" },
    .{ "border-double", "border-style:double;" },
    .{ "border-hidden", "border-style:hidden;" },
    .{ "border-none", "border-style:none;" },
    .{ "divide-solid", "border-style:solid;" },
    .{ "divide-dashed", "border-style:dashed;" },
    .{ "divide-dotted", "border-style:dotted;" },
    // shadows
    .{ "shadow-xs", "box-shadow:0 1px 2px 0 rgb(0 0 0 / 0.05);" },
    .{ "shadow-sm", "box-shadow:0 1px 2px 0 rgb(0 0 0 / 0.05);" },
    .{ "shadow", "box-shadow:0 1px 3px 0 rgb(0 0 0 / 0.1),0 1px 2px -1px rgb(0 0 0 / 0.1);" },
    .{ "shadow-md", "box-shadow:0 4px 6px -1px rgb(0 0 0 / 0.1),0 2px 4px -2px rgb(0 0 0 / 0.1);" },
    .{ "shadow-lg", "box-shadow:0 10px 15px -3px rgb(0 0 0 / 0.1),0 4px 6px -4px rgb(0 0 0 / 0.1);" },
    .{ "shadow-xl", "box-shadow:0 20px 25px -5px rgb(0 0 0 / 0.1),0 8px 10px -6px rgb(0 0 0 / 0.1);" },
    .{ "shadow-2xl", "box-shadow:0 25px 50px -12px rgb(0 0 0 / 0.25);" },
    .{ "shadow-inner", "box-shadow:inset 0 2px 4px 0 rgb(0 0 0 / 0.05);" },
    .{ "shadow-none", "box-shadow:none;" },
    // outline / interaction
    .{ "outline", "outline-style:solid;" },
    .{ "outline-none", "outline:2px solid transparent;outline-offset:2px;" },
    .{ "outline-dashed", "outline-style:dashed;" },
    .{ "outline-dotted", "outline-style:dotted;" },
    .{ "outline-double", "outline-style:double;" },
    .{ "cursor-auto", "cursor:auto;" },
    .{ "cursor-default", "cursor:default;" },
    .{ "cursor-pointer", "cursor:pointer;" },
    .{ "cursor-wait", "cursor:wait;" },
    .{ "cursor-text", "cursor:text;" },
    .{ "cursor-move", "cursor:move;" },
    .{ "cursor-help", "cursor:help;" },
    .{ "cursor-progress", "cursor:progress;" },
    .{ "cursor-crosshair", "cursor:crosshair;" },
    .{ "cursor-grab", "cursor:grab;" },
    .{ "cursor-grabbing", "cursor:grabbing;" },
    .{ "cursor-not-allowed", "cursor:not-allowed;" },
    .{ "cursor-none", "cursor:none;" },
    .{ "select-none", "user-select:none;" },
    .{ "select-text", "user-select:text;" },
    .{ "select-all", "user-select:all;" },
    .{ "select-auto", "user-select:auto;" },
    .{ "pointer-events-none", "pointer-events:none;" },
    .{ "pointer-events-auto", "pointer-events:auto;" },
    .{ "resize-none", "resize:none;" },
    .{ "resize", "resize:both;" },
    .{ "resize-x", "resize:horizontal;" },
    .{ "resize-y", "resize:vertical;" },
    .{ "appearance-none", "appearance:none;" },
    .{ "appearance-auto", "appearance:auto;" },
    .{ "touch-auto", "touch-action:auto;" },
    .{ "touch-none", "touch-action:none;" },
    .{ "touch-manipulation", "touch-action:manipulation;" },
    .{ "sr-only", "position:absolute;width:1px;height:1px;padding:0;margin:-1px;overflow:hidden;clip:rect(0,0,0,0);white-space:nowrap;border-width:0;" },
    .{ "not-sr-only", "position:static;width:auto;height:auto;padding:0;margin:0;overflow:visible;clip:auto;white-space:normal;" },
    // transitions
    .{ "transition-none", "transition-property:none;" },
    .{ "transition", "transition-property:color,background-color,border-color,text-decoration-color,fill,stroke,opacity,box-shadow,transform,filter,backdrop-filter;" ++ tr_timing },
    .{ "transition-all", "transition-property:all;" ++ tr_timing },
    .{ "transition-colors", "transition-property:color,background-color,border-color,text-decoration-color,fill,stroke;" ++ tr_timing },
    .{ "transition-opacity", "transition-property:opacity;" ++ tr_timing },
    .{ "transition-shadow", "transition-property:box-shadow;" ++ tr_timing },
    .{ "transition-transform", "transition-property:transform;" ++ tr_timing },
    .{ "ease-linear", "transition-timing-function:linear;" },
    .{ "ease-in", "transition-timing-function:cubic-bezier(0.4,0,1,1);" },
    .{ "ease-out", "transition-timing-function:cubic-bezier(0,0,0.2,1);" },
    .{ "ease-in-out", "transition-timing-function:cubic-bezier(0.4,0,0.2,1);" },
    // transforms
    .{ "transform-none", "transform:none;" },
    .{ "transform-gpu", "transform:translate3d(0,0,0);" },
    .{ "origin-center", "transform-origin:center;" },
    .{ "origin-top", "transform-origin:top;" },
    .{ "origin-top-right", "transform-origin:top right;" },
    .{ "origin-right", "transform-origin:right;" },
    .{ "origin-bottom-right", "transform-origin:bottom right;" },
    .{ "origin-bottom", "transform-origin:bottom;" },
    .{ "origin-bottom-left", "transform-origin:bottom left;" },
    .{ "origin-left", "transform-origin:left;" },
    .{ "origin-top-left", "transform-origin:top left;" },
    // z / misc
    .{ "z-auto", "z-index:auto;" },
    .{ "mix-blend-multiply", "mix-blend-mode:multiply;" },
    .{ "mix-blend-screen", "mix-blend-mode:screen;" },
    .{ "mix-blend-overlay", "mix-blend-mode:overlay;" },
    .{ "will-change-transform", "will-change:transform;" },
    .{ "will-change-auto", "will-change:auto;" },
};

const Anim = struct { name: []const u8, decl: []const u8, keyframes: []const u8 };
const animations = [_]Anim{
    .{ .name = "animate-none", .decl = "animation:none;", .keyframes = "" },
    .{ .name = "animate-spin", .decl = "animation:spin 1s linear infinite;", .keyframes = "@keyframes spin{to{transform:rotate(360deg);}}" },
    .{ .name = "animate-ping", .decl = "animation:ping 1s cubic-bezier(0,0,0.2,1) infinite;", .keyframes = "@keyframes ping{75%,100%{transform:scale(2);opacity:0;}}" },
    .{ .name = "animate-pulse", .decl = "animation:pulse 2s cubic-bezier(0.4,0,0.6,1) infinite;", .keyframes = "@keyframes pulse{50%{opacity:.5;}}" },
    .{ .name = "animate-bounce", .decl = "animation:bounce 1s infinite;", .keyframes = "@keyframes bounce{0%,100%{transform:translateY(-25%);animation-timing-function:cubic-bezier(0.8,0,1,1);}50%{transform:none;animation-timing-function:cubic-bezier(0,0,0.2,1);}}" },
};

const radius_sizes = [_]Pair{
    .{ "none", "0px" },    .{ "sm", "0.125rem" }, .{ "", "0.25rem" },
    .{ "md", "0.375rem" }, .{ "lg", "0.5rem" },   .{ "xl", "0.75rem" },
    .{ "2xl", "1rem" },    .{ "3xl", "1.5rem" },  .{ "full", "9999px" },
};

const Corner = struct { key: []const u8, props: []const []const u8 };
const corners = [_]Corner{
    .{ .key = "tl", .props = &.{"border-top-left-radius"} },
    .{ .key = "tr", .props = &.{"border-top-right-radius"} },
    .{ .key = "br", .props = &.{"border-bottom-right-radius"} },
    .{ .key = "bl", .props = &.{"border-bottom-left-radius"} },
    .{ .key = "t", .props = &.{ "border-top-left-radius", "border-top-right-radius" } },
    .{ .key = "r", .props = &.{ "border-top-right-radius", "border-bottom-right-radius" } },
    .{ .key = "b", .props = &.{ "border-bottom-left-radius", "border-bottom-right-radius" } },
    .{ .key = "l", .props = &.{ "border-top-left-radius", "border-bottom-left-radius" } },
};

const Side = struct { key: []const u8, props: []const []const u8 };
const border_sides = [_]Side{
    .{ .key = "t", .props = &.{"top"} },
    .{ .key = "r", .props = &.{"right"} },
    .{ .key = "b", .props = &.{"bottom"} },
    .{ .key = "l", .props = &.{"left"} },
    .{ .key = "x", .props = &.{ "left", "right" } },
    .{ .key = "y", .props = &.{ "top", "bottom" } },
    .{ .key = "s", .props = &.{"inline-start"} },
    .{ .key = "e", .props = &.{"inline-end"} },
};

const max_widths = [_]Pair{
    .{ "none", "none" },        .{ "xs", "20rem" },         .{ "sm", "24rem" },
    .{ "md", "28rem" },         .{ "lg", "32rem" },         .{ "xl", "36rem" },
    .{ "2xl", "42rem" },        .{ "3xl", "48rem" },        .{ "4xl", "56rem" },
    .{ "5xl", "64rem" },        .{ "6xl", "72rem" },        .{ "7xl", "80rem" },
    .{ "prose", "65ch" },       .{ "screen-sm", "640px" },  .{ "screen-md", "768px" },
    .{ "screen-lg", "1024px" }, .{ "screen-xl", "1280px" }, .{ "screen-2xl", "1536px" },
};

const blur_sizes = [_]Pair{
    .{ "none", "0" },  .{ "sm", "4px" },  .{ "", "8px" },     .{ "md", "12px" },
    .{ "lg", "16px" }, .{ "xl", "24px" }, .{ "2xl", "40px" }, .{ "3xl", "64px" },
};

/// Utilities whose value can only be an arbitrary `[...]` value.
const arbitrary_props = [_]Pair{
    .{ "content", "content" },
    .{ "aspect", "aspect-ratio" },
    .{ "tracking", "letter-spacing" },
    .{ "shadow", "box-shadow" },
    .{ "flex", "flex" },
    .{ "grow", "flex-grow" },
    .{ "shrink", "flex-shrink" },
    .{ "transition", "transition-property" },
    .{ "origin", "transform-origin" },
    .{ "object", "object-position" },
    .{ "ease", "transition-timing-function" },
};

const color_rules = [_]Pair{
    .{ "bg", "background-color" },
    .{ "text", "color" },
    .{ "border", "border-color" },
    .{ "outline", "outline-color" },
    .{ "ring", "--tw-ring-color" },
    .{ "fill", "fill" },
    .{ "stroke", "stroke" },
    .{ "accent", "accent-color" },
    .{ "caret", "caret-color" },
    .{ "decoration", "text-decoration-color" },
};

const Palette = struct { name: []const u8, shades: [11][]const u8 };
const shade_names = [_][]const u8{ "50", "100", "200", "300", "400", "500", "600", "700", "800", "900", "950" };
const palette = [_]Palette{
    .{ .name = "slate", .shades = .{ "f8fafc", "f1f5f9", "e2e8f0", "cbd5e1", "94a3b8", "64748b", "475569", "334155", "1e293b", "0f172a", "020617" } },
    .{ .name = "gray", .shades = .{ "f9fafb", "f3f4f6", "e5e7eb", "d1d5db", "9ca3af", "6b7280", "4b5563", "374151", "1f2937", "111827", "030712" } },
    .{ .name = "zinc", .shades = .{ "fafafa", "f4f4f5", "e4e4e7", "d4d4d8", "a1a1aa", "71717a", "52525b", "3f3f46", "27272a", "18181b", "09090b" } },
    .{ .name = "neutral", .shades = .{ "fafafa", "f5f5f5", "e5e5e5", "d4d4d4", "a3a3a3", "737373", "525252", "404040", "262626", "171717", "0a0a0a" } },
    .{ .name = "stone", .shades = .{ "fafaf9", "f5f5f4", "e7e5e4", "d6d3d1", "a8a29e", "78716c", "57534e", "44403c", "292524", "1c1917", "0c0a09" } },
    .{ .name = "red", .shades = .{ "fef2f2", "fee2e2", "fecaca", "fca5a5", "f87171", "ef4444", "dc2626", "b91c1c", "991b1b", "7f1d1d", "450a0a" } },
    .{ .name = "orange", .shades = .{ "fff7ed", "ffedd5", "fed7aa", "fdba74", "fb923c", "f97316", "ea580c", "c2410c", "9a3412", "7c2d12", "431407" } },
    .{ .name = "amber", .shades = .{ "fffbeb", "fef3c7", "fde68a", "fcd34d", "fbbf24", "f59e0b", "d97706", "b45309", "92400e", "78350f", "451a03" } },
    .{ .name = "yellow", .shades = .{ "fefce8", "fef9c3", "fef08a", "fde047", "facc15", "eab308", "ca8a04", "a16207", "854d0e", "713f12", "422006" } },
    .{ .name = "lime", .shades = .{ "f7fee7", "ecfccb", "d9f99d", "bef264", "a3e635", "84cc16", "65a30d", "4d7c0f", "3f6212", "365314", "1a2e05" } },
    .{ .name = "green", .shades = .{ "f0fdf4", "dcfce7", "bbf7d0", "86efac", "4ade80", "22c55e", "16a34a", "15803d", "166534", "14532d", "052e16" } },
    .{ .name = "emerald", .shades = .{ "ecfdf5", "d1fae5", "a7f3d0", "6ee7b7", "34d399", "10b981", "059669", "047857", "065f46", "064e3b", "022c22" } },
    .{ .name = "teal", .shades = .{ "f0fdfa", "ccfbf1", "99f6e4", "5eead4", "2dd4bf", "14b8a6", "0d9488", "0f766e", "115e59", "134e4a", "042f2e" } },
    .{ .name = "cyan", .shades = .{ "ecfeff", "cffafe", "a5f3fc", "67e8f9", "22d3ee", "06b6d4", "0891b2", "0e7490", "155e75", "164e63", "083344" } },
    .{ .name = "sky", .shades = .{ "f0f9ff", "e0f2fe", "bae6fd", "7dd3fc", "38bdf8", "0ea5e9", "0284c7", "0369a1", "075985", "0c4a6e", "082f49" } },
    .{ .name = "blue", .shades = .{ "eff6ff", "dbeafe", "bfdbfe", "93c5fd", "60a5fa", "3b82f6", "2563eb", "1d4ed8", "1e40af", "1e3a8a", "172554" } },
    .{ .name = "indigo", .shades = .{ "eef2ff", "e0e7ff", "c7d2fe", "a5b4fc", "818cf8", "6366f1", "4f46e5", "4338ca", "3730a3", "312e81", "1e1b4b" } },
    .{ .name = "violet", .shades = .{ "f5f3ff", "ede9fe", "ddd6fe", "c4b5fd", "a78bfa", "8b5cf6", "7c3aed", "6d28d9", "5b21b6", "4c1d95", "2e1065" } },
    .{ .name = "purple", .shades = .{ "faf5ff", "f3e8ff", "e9d5ff", "d8b4fe", "c084fc", "a855f7", "9333ea", "7e22ce", "6b21a8", "581c87", "3b0764" } },
    .{ .name = "fuchsia", .shades = .{ "fdf4ff", "fae8ff", "f5d0fe", "f0abfc", "e879f9", "d946ef", "c026d3", "a21caf", "86198f", "701a75", "4a044e" } },
    .{ .name = "pink", .shades = .{ "fdf2f8", "fce7f3", "fbcfe8", "f9a8d4", "f472b6", "ec4899", "db2777", "be185d", "9d174d", "831843", "500724" } },
    .{ .name = "rose", .shades = .{ "fff1f2", "ffe4e6", "fecdd3", "fda4af", "fb7185", "f43f5e", "e11d48", "be123c", "9f1239", "881337", "4c0519" } },
};

// ───────────────────────────── variants ─────────────────────────────

const Breakpoint = struct { name: []const u8, min: []const u8, max: []const u8 };
const breakpoints = [_]Breakpoint{
    .{ .name = "sm", .min = "(min-width:640px)", .max = "(max-width:639.98px)" },
    .{ .name = "md", .min = "(min-width:768px)", .max = "(max-width:767.98px)" },
    .{ .name = "lg", .min = "(min-width:1024px)", .max = "(max-width:1023.98px)" },
    .{ .name = "xl", .min = "(min-width:1280px)", .max = "(max-width:1279.98px)" },
    .{ .name = "2xl", .min = "(min-width:1536px)", .max = "(max-width:1535.98px)" },
};

const media_variants = [_]Pair{
    .{ "motion-safe", "(prefers-reduced-motion:no-preference)" },
    .{ "motion-reduce", "(prefers-reduced-motion:reduce)" },
    .{ "print", "print" },
    .{ "portrait", "(orientation:portrait)" },
    .{ "landscape", "(orientation:landscape)" },
};

const state_variants = [_]Pair{
    .{ "hover", ":hover" },
    .{ "focus", ":focus" },
    .{ "focus-visible", ":focus-visible" },
    .{ "focus-within", ":focus-within" },
    .{ "active", ":active" },
    .{ "visited", ":visited" },
    .{ "disabled", ":disabled" },
    .{ "enabled", ":enabled" },
    .{ "checked", ":checked" },
    .{ "indeterminate", ":indeterminate" },
    .{ "required", ":required" },
    .{ "optional", ":optional" },
    .{ "invalid", ":invalid" },
    .{ "valid", ":valid" },
    .{ "read-only", ":read-only" },
    .{ "placeholder-shown", ":placeholder-shown" },
    .{ "empty", ":empty" },
    .{ "first", ":first-child" },
    .{ "last", ":last-child" },
    .{ "only", ":only-child" },
    .{ "odd", ":nth-child(odd)" },
    .{ "even", ":nth-child(even)" },
    .{ "first-of-type", ":first-of-type" },
    .{ "last-of-type", ":last-of-type" },
    .{ "open", "[open]" },
};

const element_variants = [_]Pair{
    .{ "before", "::before" },
    .{ "after", "::after" },
    .{ "placeholder", "::placeholder" },
    .{ "selection", "::selection" },
    .{ "marker", "::marker" },
    .{ "file", "::file-selector-button" },
    .{ "first-line", "::first-line" },
    .{ "first-letter", "::first-letter" },
    .{ "backdrop", "::backdrop" },
};

// ───────────────────────────── helpers ─────────────────────────────

fn lookup(table: []const Pair, key: []const u8) ?[]const u8 {
    for (table) |entry| {
        if (std.mem.eql(u8, entry[0], key)) return entry[1];
    }
    return null;
}

fn hasPrefix(name: []const u8, prefix: []const u8) bool {
    return name.len > prefix.len and name[prefix.len] == '-' and std.mem.startsWith(u8, name, prefix);
}

fn allDigits(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| {
        if (!std.ascii.isDigit(c)) return false;
    }
    return true;
}

fn appendFmt(a: Allocator, out: *std.ArrayList(u8), comptime f: []const u8, args: anytype) !void {
    const s = try std.fmt.allocPrint(a, f, args);
    try out.appendSlice(a, s);
}

fn bracketInner(v: []const u8) ?[]const u8 {
    if (v.len >= 2 and v[0] == '[' and v[v.len - 1] == ']') return v[1 .. v.len - 1];
    return null;
}

fn isArbitrary(v: []const u8) bool {
    return bracketInner(v) != null or (v.len > 3 and v[0] == '(' and v[v.len - 1] == ')' and std.mem.startsWith(u8, v[1..], "--"));
}

fn isColorArbitrary(v: []const u8) bool {
    const inner = bracketInner(v) orelse return false;
    const starts = [_][]const u8{ "#", "rgb", "hsl", "hwb", "oklch", "oklab", "lab(", "lch(", "color:", "color-mix" };
    for (starts) |p| {
        if (std.mem.startsWith(u8, inner, p)) return true;
    }
    return false;
}

/// `[...]` or `(--var)` → CSS value. Underscores become spaces; `color:`/`length:` hints are dropped.
fn arbitraryValue(a: Allocator, v: []const u8) !?[]const u8 {
    if (bracketInner(v)) |raw| {
        var inner = raw;
        const hints = [_][]const u8{ "color:", "length:", "percentage:", "number:", "image:", "family-name:" };
        for (hints) |h| {
            if (std.mem.startsWith(u8, inner, h)) {
                inner = inner[h.len..];
                break;
            }
        }
        if (inner.len == 0) return null;
        const out = try a.dupe(u8, inner);
        for (out) |*c| {
            if (c.* == '_') c.* = ' ';
        }
        return out;
    }
    if (v.len > 3 and v[0] == '(' and v[v.len - 1] == ')' and std.mem.startsWith(u8, v[1..], "--")) {
        return try std.fmt.allocPrint(a, "var({s})", .{v[1 .. v.len - 1]});
    }
    return null;
}

fn negate(a: Allocator, value: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "calc({s} * -1)", .{value});
}

// ───────────────────────────── values ─────────────────────────────

const Kind = enum { padding, margin, gap, inset, size, translate, space };

fn remValue(a: Allocator, v: []const u8) !?[]const u8 {
    if (v.len == 0 or !std.ascii.isDigit(v[0])) return null;
    const n = std.fmt.parseFloat(f64, v) catch return null;
    return try std.fmt.allocPrint(a, "{d}rem", .{n * 0.25});
}

fn fractionValue(a: Allocator, v: []const u8) !?[]const u8 {
    const slash = std.mem.indexOfScalar(u8, v, '/') orelse return null;
    const num = std.fmt.parseFloat(f64, v[0..slash]) catch return null;
    const den = std.fmt.parseFloat(f64, v[slash + 1 ..]) catch return null;
    if (den == 0) return null;
    return try std.fmt.allocPrint(a, "{d}%", .{num / den * 100});
}

fn lengthValue(a: Allocator, v: []const u8, kind: Kind, is_width: bool) !?[]const u8 {
    if (try arbitraryValue(a, v)) |x| return x;
    if (std.mem.eql(u8, v, "px")) return "1px";
    if ((kind == .margin or kind == .inset or kind == .size) and std.mem.eql(u8, v, "auto")) return "auto";
    if (kind == .inset or kind == .size or kind == .translate) {
        if (std.mem.eql(u8, v, "full")) return "100%";
        if (try fractionValue(a, v)) |f| return f;
    }
    if (kind == .size) {
        if (std.mem.eql(u8, v, "screen")) return if (is_width) "100vw" else "100vh";
        if (std.mem.eql(u8, v, "min")) return "min-content";
        if (std.mem.eql(u8, v, "max")) return "max-content";
        if (std.mem.eql(u8, v, "fit")) return "fit-content";
        if (!is_width) {
            if (std.mem.eql(u8, v, "dvh")) return "100dvh";
            if (std.mem.eql(u8, v, "svh")) return "100svh";
            if (std.mem.eql(u8, v, "lvh")) return "100lvh";
        }
    }
    return remValue(a, v);
}

// ───────────────────────────── colors ─────────────────────────────

fn hexOf(v: []const u8) ?[]const u8 {
    const dash = std.mem.lastIndexOfScalar(u8, v, '-') orelse return null;
    const name = v[0..dash];
    const shade = v[dash + 1 ..];
    for (palette) |p| {
        if (!std.mem.eql(u8, p.name, name)) continue;
        for (shade_names, 0..) |s, i| {
            if (std.mem.eql(u8, s, shade)) return p.shades[i];
        }
    }
    return null;
}

fn colorValue(a: Allocator, v: []const u8) !?[]const u8 {
    if (std.mem.eql(u8, v, "white")) return "#ffffff";
    if (std.mem.eql(u8, v, "black")) return "#000000";
    if (std.mem.eql(u8, v, "transparent")) return "transparent";
    if (std.mem.eql(u8, v, "current")) return "currentColor";
    if (std.mem.eql(u8, v, "inherit")) return "inherit";
    if (hexOf(v)) |h| return try std.fmt.allocPrint(a, "#{s}", .{h});
    return arbitraryValue(a, v);
}

fn applyOpacity(a: Allocator, color: []const u8, modifier: []const u8) !?[]const u8 {
    var alpha: f64 = undefined;
    if (bracketInner(modifier)) |inner| {
        alpha = std.fmt.parseFloat(f64, inner) catch return null;
    } else {
        const n = std.fmt.parseFloat(f64, modifier) catch return null;
        alpha = n / 100;
    }
    if (color.len == 7 and color[0] == '#') {
        const r = std.fmt.parseInt(u8, color[1..3], 16) catch return null;
        const g = std.fmt.parseInt(u8, color[3..5], 16) catch return null;
        const b = std.fmt.parseInt(u8, color[5..7], 16) catch return null;
        return try std.fmt.allocPrint(a, "rgb({d} {d} {d} / {d})", .{ r, g, b, alpha });
    }
    return try std.fmt.allocPrint(a, "color-mix(in srgb,{s} {d}%,transparent)", .{ color, alpha * 100 });
}

/// Resolves `red-500`, `red-500/50`, `[#fff]/[.3]` … to a CSS color.
fn colorWithModifier(a: Allocator, v: []const u8) !?[]const u8 {
    var base = v;
    var modifier: ?[]const u8 = null;
    if (std.mem.lastIndexOfScalar(u8, v, '/')) |i| {
        if (std.mem.indexOfScalarPos(u8, v, i, ']') == null) {
            base = v[0..i];
            modifier = v[i + 1 ..];
        }
    }
    var color = (try colorValue(a, base)) orelse return null;
    if (modifier) |m| color = (try applyOpacity(a, color, m)) orelse return null;
    return color;
}

fn colorDecl(a: Allocator, prop: []const u8, v: []const u8) !?[]const u8 {
    const color = (try colorWithModifier(a, v)) orelse return null;
    return try std.fmt.allocPrint(a, "{s}:{s};", .{ prop, color });
}

// ───────────────────────────── utility families ─────────────────────────────

const SpaceRule = struct { prefix: []const u8, props: []const []const u8, kind: Kind };
const space_rules = [_]SpaceRule{
    .{ .prefix = "p", .props = &.{"padding"}, .kind = .padding },
    .{ .prefix = "px", .props = &.{ "padding-left", "padding-right" }, .kind = .padding },
    .{ .prefix = "py", .props = &.{ "padding-top", "padding-bottom" }, .kind = .padding },
    .{ .prefix = "pt", .props = &.{"padding-top"}, .kind = .padding },
    .{ .prefix = "pr", .props = &.{"padding-right"}, .kind = .padding },
    .{ .prefix = "pb", .props = &.{"padding-bottom"}, .kind = .padding },
    .{ .prefix = "pl", .props = &.{"padding-left"}, .kind = .padding },
    .{ .prefix = "ps", .props = &.{"padding-inline-start"}, .kind = .padding },
    .{ .prefix = "pe", .props = &.{"padding-inline-end"}, .kind = .padding },
    .{ .prefix = "m", .props = &.{"margin"}, .kind = .margin },
    .{ .prefix = "mx", .props = &.{ "margin-left", "margin-right" }, .kind = .margin },
    .{ .prefix = "my", .props = &.{ "margin-top", "margin-bottom" }, .kind = .margin },
    .{ .prefix = "mt", .props = &.{"margin-top"}, .kind = .margin },
    .{ .prefix = "mr", .props = &.{"margin-right"}, .kind = .margin },
    .{ .prefix = "mb", .props = &.{"margin-bottom"}, .kind = .margin },
    .{ .prefix = "ml", .props = &.{"margin-left"}, .kind = .margin },
    .{ .prefix = "ms", .props = &.{"margin-inline-start"}, .kind = .margin },
    .{ .prefix = "me", .props = &.{"margin-inline-end"}, .kind = .margin },
    .{ .prefix = "gap", .props = &.{"gap"}, .kind = .gap },
    .{ .prefix = "gap-x", .props = &.{"column-gap"}, .kind = .gap },
    .{ .prefix = "gap-y", .props = &.{"row-gap"}, .kind = .gap },
    .{ .prefix = "inset", .props = &.{"inset"}, .kind = .inset },
    .{ .prefix = "inset-x", .props = &.{ "left", "right" }, .kind = .inset },
    .{ .prefix = "inset-y", .props = &.{ "top", "bottom" }, .kind = .inset },
    .{ .prefix = "top", .props = &.{"top"}, .kind = .inset },
    .{ .prefix = "right", .props = &.{"right"}, .kind = .inset },
    .{ .prefix = "bottom", .props = &.{"bottom"}, .kind = .inset },
    .{ .prefix = "left", .props = &.{"left"}, .kind = .inset },
    .{ .prefix = "start", .props = &.{"inset-inline-start"}, .kind = .inset },
    .{ .prefix = "end", .props = &.{"inset-inline-end"}, .kind = .inset },
    .{ .prefix = "w", .props = &.{"width"}, .kind = .size },
    .{ .prefix = "h", .props = &.{"height"}, .kind = .size },
    .{ .prefix = "size", .props = &.{ "width", "height" }, .kind = .size },
    .{ .prefix = "min-w", .props = &.{"min-width"}, .kind = .size },
    .{ .prefix = "min-h", .props = &.{"min-height"}, .kind = .size },
    .{ .prefix = "max-w", .props = &.{"max-width"}, .kind = .size },
    .{ .prefix = "max-h", .props = &.{"max-height"}, .kind = .size },
    .{ .prefix = "basis", .props = &.{"flex-basis"}, .kind = .size },
    .{ .prefix = "indent", .props = &.{"text-indent"}, .kind = .padding },
    .{ .prefix = "leading", .props = &.{"line-height"}, .kind = .padding },
    .{ .prefix = "translate-x", .props = &.{"--tw-translate-x"}, .kind = .translate },
    .{ .prefix = "translate-y", .props = &.{"--tw-translate-y"}, .kind = .translate },
};

fn spaceUtil(a: Allocator, name: []const u8, neg: bool) !?Util {
    for (space_rules) |r| {
        if (!hasPrefix(name, r.prefix)) continue;
        const v = name[r.prefix.len + 1 ..];
        if (neg and (r.kind == .padding or r.kind == .gap or r.kind == .size)) continue;
        const is_width = std.mem.indexOf(u8, r.props[0], "width") != null;
        var value = (try lengthValue(a, v, r.kind, is_width)) orelse continue;
        if (neg) {
            if (std.mem.eql(u8, value, "auto")) continue;
            value = try negate(a, value);
        }
        var out: std.ArrayList(u8) = .empty;
        for (r.props) |p| try appendFmt(a, &out, "{s}:{s};", .{ p, value });
        if (r.kind == .translate) {
            try out.appendSlice(a, "translate:var(--tw-translate-x,0) var(--tw-translate-y,0);");
        }
        return .{ .decls = out.items };
    }
    return null;
}

const between_suffix = " > :not([hidden]) ~ :not([hidden])";
const between_conditional_suffix = " > :not([hidden]) ~ [data-n-i] > *";

fn spaceBetweenUtil(a: Allocator, name: []const u8, neg: bool) !?Util {
    const axes = [_]Pair{ .{ "space-x", "margin-left" }, .{ "space-y", "margin-top" } };
    for (axes) |ax| {
        if (!hasPrefix(name, ax[0])) continue;
        var value = (try lengthValue(a, name[ax[0].len + 1 ..], .space, true)) orelse continue;
        if (neg) value = try negate(a, value);
        return .{
            .decls = try std.fmt.allocPrint(a, "{s}:{s};", .{ ax[1], value }),
            .suffix = between_suffix,
            .alternate_suffix = between_conditional_suffix,
        };
    }
    return null;
}

fn divideUtil(a: Allocator, name: []const u8) !?Util {
    if (!std.mem.startsWith(u8, name, "divide-")) return null;
    const rest = name["divide-".len..];
    const axes = [_]Pair{ .{ "x", "left" }, .{ "y", "top" } };
    for (axes) |ax| {
        if (rest.len >= 1 and rest[0] == ax[0][0] and (rest.len == 1 or (rest.len > 2 and rest[1] == '-'))) {
            const width_text = if (rest.len == 1) "1" else rest[2..];
            const w = (try borderWidth(a, width_text)) orelse continue;
            return .{
                .decls = try std.fmt.allocPrint(a, "border-{s}-width:{s};border-{s}-style:solid;", .{ ax[1], w, ax[1] }),
                .suffix = between_suffix,
            };
        }
    }
    if (try colorDecl(a, "border-color", rest)) |d| return .{ .decls = d, .suffix = between_suffix };
    return null;
}

const NumKind = enum { int, div100, unit };
const NumRule = struct { prefix: []const u8, prop: []const u8, kind: NumKind = .int, unit: []const u8 = "", allow_neg: bool = false };
const num_rules = [_]NumRule{
    .{ .prefix = "z", .prop = "z-index", .allow_neg = true },
    .{ .prefix = "order", .prop = "order", .allow_neg = true },
    .{ .prefix = "opacity", .prop = "opacity", .kind = .div100 },
    .{ .prefix = "duration", .prop = "transition-duration", .kind = .unit, .unit = "ms" },
    .{ .prefix = "delay", .prop = "transition-delay", .kind = .unit, .unit = "ms" },
    .{ .prefix = "rotate", .prop = "rotate", .kind = .unit, .unit = "deg", .allow_neg = true },
    .{ .prefix = "scale", .prop = "scale", .kind = .div100, .allow_neg = true },
    .{ .prefix = "outline-offset", .prop = "outline-offset", .kind = .unit, .unit = "px", .allow_neg = true },
    .{ .prefix = "underline-offset", .prop = "text-underline-offset", .kind = .unit, .unit = "px" },
    .{ .prefix = "decoration", .prop = "text-decoration-thickness", .kind = .unit, .unit = "px" },
    .{ .prefix = "stroke", .prop = "stroke-width" },
    .{ .prefix = "columns", .prop = "columns" },
};

fn numUtil(a: Allocator, name: []const u8, neg: bool) !?Util {
    for (num_rules) |r| {
        if (!hasPrefix(name, r.prefix)) continue;
        if (neg and !r.allow_neg) continue;
        const v = name[r.prefix.len + 1 ..];
        var value: []const u8 = undefined;
        if (try arbitraryValue(a, v)) |x| {
            value = x;
        } else if (v.len == 0 or !std.ascii.isDigit(v[0])) {
            continue;
        } else switch (r.kind) {
            .int => {
                if (!allDigits(v)) continue;
                value = v;
            },
            .div100 => {
                const n = std.fmt.parseFloat(f64, v) catch continue;
                value = try std.fmt.allocPrint(a, "{d}", .{n / 100});
            },
            .unit => {
                _ = std.fmt.parseFloat(f64, v) catch continue;
                value = try std.fmt.allocPrint(a, "{s}{s}", .{ v, r.unit });
            },
        }
        if (neg) value = try std.fmt.allocPrint(a, "-{s}", .{value});
        return .{ .decls = try std.fmt.allocPrint(a, "{s}:{s};", .{ r.prop, value }) };
    }
    return null;
}

fn radiusValue(a: Allocator, size: []const u8) !?[]const u8 {
    if (lookup(&radius_sizes, size)) |r| return r;
    return arbitraryValue(a, size);
}

fn roundedUtil(a: Allocator, name: []const u8) !?Util {
    if (!std.mem.startsWith(u8, name, "rounded")) return null;
    const rest = name["rounded".len..];
    var out: std.ArrayList(u8) = .empty;
    if (rest.len == 0) {
        return .{ .decls = "border-radius:0.25rem;" };
    }
    if (rest[0] != '-') return null;
    const tail = rest[1..];
    for (corners) |c| {
        var size: []const u8 = undefined;
        if (std.mem.eql(u8, tail, c.key)) {
            size = "";
        } else if (tail.len > c.key.len + 1 and std.mem.startsWith(u8, tail, c.key) and tail[c.key.len] == '-') {
            size = tail[c.key.len + 1 ..];
        } else continue;
        const value = (try radiusValue(a, size)) orelse return null;
        for (c.props) |p| try appendFmt(a, &out, "{s}:{s};", .{ p, value });
        return .{ .decls = out.items };
    }
    const value = (try radiusValue(a, tail)) orelse return null;
    return .{ .decls = try std.fmt.allocPrint(a, "border-radius:{s};", .{value}) };
}

fn borderWidth(a: Allocator, v: []const u8) !?[]const u8 {
    if (allDigits(v)) return try std.fmt.allocPrint(a, "{s}px", .{v});
    if (isArbitrary(v) and !isColorArbitrary(v)) return arbitraryValue(a, v);
    return null;
}

fn borderUtil(a: Allocator, name: []const u8) !?Util {
    if (std.mem.eql(u8, name, "border")) return .{ .decls = "border-width:1px;border-style:solid;" };
    if (!std.mem.startsWith(u8, name, "border-")) return null;
    const rest = name["border-".len..];
    for (border_sides) |side| {
        const v: []const u8 = if (std.mem.eql(u8, rest, side.key))
            "1"
        else if (rest.len > side.key.len + 1 and std.mem.startsWith(u8, rest, side.key) and rest[side.key.len] == '-')
            rest[side.key.len + 1 ..]
        else
            continue;
        var out: std.ArrayList(u8) = .empty;
        if (try borderWidth(a, v)) |w| {
            for (side.props) |p| try appendFmt(a, &out, "border-{s}-width:{s};border-{s}-style:solid;", .{ p, w, p });
        } else {
            for (side.props) |p| {
                const prop = try std.fmt.allocPrint(a, "border-{s}-color", .{p});
                const d = (try colorDecl(a, prop, v)) orelse return null;
                try out.appendSlice(a, d);
            }
        }
        return .{ .decls = out.items };
    }
    if (try borderWidth(a, rest)) |w| {
        return .{ .decls = try std.fmt.allocPrint(a, "border-width:{s};border-style:solid;", .{w}) };
    }
    return null;
}

fn ringUtil(a: Allocator, name: []const u8) !?Util {
    var width: []const u8 = undefined;
    if (std.mem.eql(u8, name, "ring")) {
        width = "3";
    } else if (hasPrefix(name, "ring") and allDigits(name[5..])) {
        width = name[5..];
    } else return null;
    return .{ .decls = try std.fmt.allocPrint(a, "box-shadow:0 0 0 {s}px var(--tw-ring-color,rgb(59 130 246 / 0.5));", .{width}) };
}

fn outlineUtil(a: Allocator, name: []const u8) !?Util {
    if (hasPrefix(name, "outline") and allDigits(name[8..])) {
        return .{ .decls = try std.fmt.allocPrint(a, "outline-width:{s}px;outline-style:solid;", .{name[8..]}) };
    }
    return null;
}

fn gridUtil(a: Allocator, name: []const u8) !?Util {
    const tracks = [_]Pair{ .{ "grid-cols", "grid-template-columns" }, .{ "grid-rows", "grid-template-rows" } };
    for (tracks) |t| {
        if (!hasPrefix(name, t[0])) continue;
        const v = name[t[0].len + 1 ..];
        if (allDigits(v)) return .{ .decls = try std.fmt.allocPrint(a, "{s}:repeat({s},minmax(0,1fr));", .{ t[1], v }) };
        if (std.mem.eql(u8, v, "none")) return .{ .decls = try std.fmt.allocPrint(a, "{s}:none;", .{t[1]}) };
        if (try arbitraryValue(a, v)) |x| return .{ .decls = try std.fmt.allocPrint(a, "{s}:{s};", .{ t[1], x }) };
    }
    const spans = [_]Pair{ .{ "col-span", "grid-column" }, .{ "row-span", "grid-row" } };
    for (spans) |s| {
        if (!hasPrefix(name, s[0])) continue;
        const v = name[s[0].len + 1 ..];
        if (allDigits(v)) return .{ .decls = try std.fmt.allocPrint(a, "{s}:span {s} / span {s};", .{ s[1], v, v }) };
        if (std.mem.eql(u8, v, "full")) return .{ .decls = try std.fmt.allocPrint(a, "{s}:1 / -1;", .{s[1]}) };
    }
    const edges = [_]Pair{
        .{ "col-start", "grid-column-start" }, .{ "col-end", "grid-column-end" },
        .{ "row-start", "grid-row-start" },    .{ "row-end", "grid-row-end" },
    };
    for (edges) |e| {
        if (!hasPrefix(name, e[0])) continue;
        const v = name[e[0].len + 1 ..];
        if (allDigits(v) or std.mem.eql(u8, v, "auto")) return .{ .decls = try std.fmt.allocPrint(a, "{s}:{s};", .{ e[1], v }) };
        if (try arbitraryValue(a, v)) |x| return .{ .decls = try std.fmt.allocPrint(a, "{s}:{s};", .{ e[1], x }) };
    }
    return null;
}

fn filterUtil(a: Allocator, name: []const u8) !?Util {
    var prop: []const u8 = "filter";
    var rest = name;
    if (std.mem.startsWith(u8, name, "backdrop-")) {
        prop = "backdrop-filter";
        rest = name["backdrop-".len..];
    }
    // blur
    if (std.mem.eql(u8, rest, "blur") or hasPrefix(rest, "blur")) {
        const size = if (rest.len == 4) "" else rest[5..];
        const value = lookup(&blur_sizes, size) orelse ((try arbitraryValue(a, size)) orelse return null);
        return .{ .decls = try std.fmt.allocPrint(a, "{s}:blur({s});", .{ prop, value }) };
    }
    // hue-rotate
    if (hasPrefix(rest, "hue-rotate")) {
        const v = rest["hue-rotate-".len..];
        if (allDigits(v)) return .{ .decls = try std.fmt.allocPrint(a, "{s}:hue-rotate({s}deg);", .{ prop, v }) };
        return null;
    }
    // percentage filters
    const fns = [_][]const u8{ "brightness", "contrast", "saturate", "grayscale", "invert", "sepia" };
    for (fns) |f| {
        if (std.mem.eql(u8, rest, f)) {
            if (std.mem.eql(u8, f, "grayscale") or std.mem.eql(u8, f, "invert") or std.mem.eql(u8, f, "sepia")) {
                return .{ .decls = try std.fmt.allocPrint(a, "{s}:{s}(1);", .{ prop, f }) };
            }
            continue;
        }
        if (!hasPrefix(rest, f)) continue;
        const v = rest[f.len + 1 ..];
        if (try arbitraryValue(a, v)) |x| return .{ .decls = try std.fmt.allocPrint(a, "{s}:{s}({s});", .{ prop, f, x }) };
        if (v.len > 0 and std.ascii.isDigit(v[0])) {
            const n = std.fmt.parseFloat(f64, v) catch return null;
            return .{ .decls = try std.fmt.allocPrint(a, "{s}:{s}({d});", .{ prop, f, n / 100 }) };
        }
    }
    return null;
}

fn gradientUtil(a: Allocator, name: []const u8) !?Util {
    const kinds = [_][]const u8{ "from", "via", "to" };
    for (kinds, 0..) |k, i| {
        if (!hasPrefix(name, k)) continue;
        const color = (try colorWithModifier(a, name[k.len + 1 ..])) orelse continue;
        const decls = switch (i) {
            0 => try std.fmt.allocPrint(a, "--tw-gradient-from:{s};--tw-gradient-stops:var(--tw-gradient-from),var(--tw-gradient-to,transparent);", .{color}),
            1 => try std.fmt.allocPrint(a, "--tw-gradient-stops:var(--tw-gradient-from),{s},var(--tw-gradient-to,transparent);", .{color}),
            else => try std.fmt.allocPrint(a, "--tw-gradient-to:{s};", .{color}),
        };
        return .{ .decls = decls, .rank = @intCast(i) };
    }
    return null;
}

fn animationUtil(name: []const u8) ?Util {
    for (animations) |an| {
        if (std.mem.eql(u8, an.name, name)) return .{ .decls = an.decl, .extra = an.keyframes };
    }
    return null;
}

fn miscUtil(a: Allocator, name: []const u8) !?Util {
    if (std.mem.startsWith(u8, name, "max-w-")) {
        if (lookup(&max_widths, name["max-w-".len..])) |w| {
            return .{ .decls = try std.fmt.allocPrint(a, "max-width:{s};", .{w}) };
        }
    }
    if (hasPrefix(name, "line-clamp")) {
        const v = name["line-clamp-".len..];
        if (allDigits(v)) {
            return .{ .decls = try std.fmt.allocPrint(a, "overflow:hidden;display:-webkit-box;-webkit-box-orient:vertical;-webkit-line-clamp:{s};", .{v}) };
        }
    }
    if (hasPrefix(name, "font")) {
        const v = name["font-".len..];
        if (try arbitraryValue(a, v)) |x| {
            const prop: []const u8 = if (allDigits(x)) "font-weight" else "font-family";
            return .{ .decls = try std.fmt.allocPrint(a, "{s}:{s};", .{ prop, x }) };
        }
    }
    for (arbitrary_props) |p| {
        if (!hasPrefix(name, p[0])) continue;
        if (try arbitraryValue(a, name[p[0].len + 1 ..])) |x| {
            return .{ .decls = try std.fmt.allocPrint(a, "{s}:{s};", .{ p[1], x }) };
        }
    }
    return null;
}

fn colorUtil(a: Allocator, name: []const u8) !?Util {
    for (color_rules) |r| {
        if (!hasPrefix(name, r[0])) continue;
        const v = name[r[0].len + 1 ..];
        if (std.mem.eql(u8, r[0], "bg")) {
            if (bracketInner(v)) |inner| {
                if (std.mem.startsWith(u8, inner, "url(") or std.mem.indexOf(u8, inner, "gradient(") != null) {
                    if (try arbitraryValue(a, v)) |x| return .{ .decls = try std.fmt.allocPrint(a, "background-image:{s};", .{x}) };
                }
            }
        }
        if (std.mem.eql(u8, r[0], "text") and isArbitrary(v) and !isColorArbitrary(v)) {
            if (try arbitraryValue(a, v)) |x| return .{ .decls = try std.fmt.allocPrint(a, "font-size:{s};", .{x}) };
        }
        if (try colorDecl(a, r[1], v)) |d| return .{ .decls = d };
    }
    return null;
}

/// Resolves one utility (no variants, no `!`) to its declarations.
fn resolveUtility(a: Allocator, input: []const u8) !?Util {
    // Arbitrary property: [mask-type:alpha]
    if (input.len > 2 and input[0] == '[' and input[input.len - 1] == ']') {
        const inner = input[1 .. input.len - 1];
        if (std.mem.indexOfScalar(u8, inner, ':') == null) return null;
        const body = (try arbitraryValue(a, input)) orelse return null;
        return .{ .decls = try std.fmt.allocPrint(a, "{s};", .{body}) };
    }

    var name = input;
    var neg = false;
    if (name.len > 1 and name[0] == '-') {
        neg = true;
        name = name[1..];
    }

    if (!neg) {
        if (lookup(&fixed_utilities, name)) |css| return .{ .decls = css };
        if (animationUtil(name)) |u| return u;
        if (try roundedUtil(a, name)) |u| return u;
        if (try borderUtil(a, name)) |u| return u;
        if (try ringUtil(a, name)) |u| return u;
        if (try outlineUtil(a, name)) |u| return u;
        if (try gridUtil(a, name)) |u| return u;
        if (try filterUtil(a, name)) |u| return u;
        if (try gradientUtil(a, name)) |u| return u;
        if (try divideUtil(a, name)) |u| return u;
        if (try miscUtil(a, name)) |u| return u;
        if (try colorUtil(a, name)) |u| return u;
    }
    if (try spaceBetweenUtil(a, name, neg)) |u| return u;
    if (try spaceUtil(a, name, neg)) |u| return u;
    if (try numUtil(a, name, neg)) |u| return u;
    return null;
}

// ───────────────────────────── rule generation ─────────────────────────────

const Rule = struct { bp: u8, vr: u8, ur: u8, index: usize, text: []const u8 };

fn ruleLessThan(_: void, x: Rule, y: Rule) bool {
    if (x.bp != y.bp) return x.bp < y.bp;
    if (x.vr != y.vr) return x.vr < y.vr;
    if (x.ur != y.ur) return x.ur < y.ur;
    return x.index < y.index;
}

fn appendEscaped(a: Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    for (s, 0..) |c, i| {
        if (i == 0 and std.ascii.isDigit(c)) {
            try out.appendSlice(a, "\\3");
            try out.append(a, c);
            try out.append(a, ' ');
        } else if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_') {
            try out.append(a, c);
        } else {
            try out.append(a, '\\');
            try out.append(a, c);
        }
    }
}

fn markImportant(a: Allocator, decls: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.splitScalar(u8, decls, ';');
    while (it.next()) |d| {
        if (d.len == 0) continue;
        try out.appendSlice(a, d);
        try out.appendSlice(a, " !important;");
    }
    return out.items;
}

/// Strips the braces and quotes that wrap class names inside Norsa bindings,
/// so `class="py-3 {open ? 'block' : 'hidden'}"` still contributes the `block`
/// and `hidden` utilities.
fn trimBindingNoise(token: []const u8) []const u8 {
    const noise = "{}'\"";
    var start: usize = 0;
    while (start < token.len and std.mem.indexOfScalar(u8, noise, token[start]) != null) start += 1;
    var end: usize = token.len;
    while (end > start and std.mem.indexOfScalar(u8, noise, token[end - 1]) != null) end -= 1;
    return token[start..end];
}

fn splitVariants(a: Allocator, name: []const u8) !std.ArrayList([]const u8) {
    var list: std.ArrayList([]const u8) = .empty;
    var depth: usize = 0;
    var start: usize = 0;
    for (name, 0..) |c, i| {
        switch (c) {
            '[', '(' => depth += 1,
            ']', ')' => {
                if (depth > 0) depth -= 1;
            },
            ':' => {
                if (depth == 0) {
                    try list.append(a, name[start..i]);
                    start = i + 1;
                }
            },
            else => {},
        }
    }
    try list.append(a, name[start..]);
    return list;
}

const Generator = struct {
    arena: Allocator,
    seen: std.StringHashMapUnmanaged(void) = .empty,
    rules: std.ArrayList(Rule) = .empty,

    fn scan(self: *Generator, source: []const u8) !void {
        var cursor: usize = 0;
        while (cursor < source.len) {
            const class_pos = std.mem.indexOfPos(u8, source, cursor, "class=") orelse break;
            const value_start = class_pos + "class=".len;
            if (value_start >= source.len or (source[value_start] != '\'' and source[value_start] != '"')) {
                cursor = value_start;
                continue;
            }
            const quote = source[value_start];
            const content_start = value_start + 1;
            const content_end = std.mem.indexOfScalarPos(u8, source, content_start, quote) orelse return;
            var classes = std.mem.tokenizeAny(u8, source[content_start..content_end], " \t\r\n");
            while (classes.next()) |class_name| try self.addClass(class_name);
            cursor = content_end + 1;
        }

        cursor = 0;
        while (std.mem.indexOfPos(u8, source, cursor, "<norsa:script>")) |script_start| {
            const content_start = script_start + "<norsa:script>".len;
            const script_end = std.mem.indexOfPos(u8, source, content_start, "</norsa:script>") orelse return;
            try self.scanScriptStrings(source[content_start..script_end]);
            cursor = script_end + "</norsa:script>".len;
        }
    }

    fn scanScriptStrings(self: *Generator, source: []const u8) !void {
        var cursor: usize = 0;
        while (cursor < source.len) {
            if (source[cursor] == '/' and cursor + 1 < source.len and source[cursor + 1] == '/') {
                while (cursor < source.len and source[cursor] != '\n') cursor += 1;
                continue;
            }
            if (source[cursor] == '/' and cursor + 1 < source.len and source[cursor + 1] == '*') {
                const closed = std.mem.indexOfPos(u8, source, cursor + 2, "*/");
                cursor = if (closed) |at| at + 2 else source.len;
                continue;
            }
            const quote = source[cursor];
            if (quote != '\'' and quote != '"' and quote != '`') {
                cursor += 1;
                continue;
            }
            const start = cursor + 1;
            cursor = start;
            while (cursor < source.len) {
                if (source[cursor] == '\\' and cursor + 1 < source.len) {
                    cursor += 2;
                    continue;
                }
                if (source[cursor] == quote) break;
                cursor += 1;
            }
            var classes = std.mem.tokenizeAny(u8, source[start..cursor], " \t\r\n");
            while (classes.next()) |class_name| try self.addClass(class_name);
            if (cursor < source.len) cursor += 1;
        }
    }

    fn addClass(self: *Generator, raw: []const u8) !void {
        const trimmed = trimBindingNoise(raw);
        if (trimmed.len == 0) return;
        if (self.seen.contains(trimmed)) return;
        const a = self.arena;
        const name = try a.dupe(u8, trimmed);
        try self.seen.put(a, name, {});

        const parts = (try splitVariants(a, name)).items;
        var utility = parts[parts.len - 1];
        var important = false;
        if (utility.len > 1 and utility[0] == '!') {
            important = true;
            utility = utility[1..];
        }
        if (utility.len > 1 and utility[utility.len - 1] == '!') {
            important = true;
            utility = utility[0 .. utility.len - 1];
        }
        const util = (try resolveUtility(a, utility)) orelse return;

        var pseudo_classes: std.ArrayList(u8) = .empty;
        var pseudo_element: []const u8 = "";
        // Every ancestor variant is kept, in the order written, so
        // `dark:peer-checked:` becomes `.dark .peer:checked ~ .…` rather than
        // the last variant replacing the ones before it.
        var ancestors: std.ArrayList(u8) = .empty;
        var medias: std.ArrayList([]const u8) = .empty;
        var bp: u8 = 0;
        var vr: u8 = 0;

        variants: for (parts[0 .. parts.len - 1]) |variant| {
            for (breakpoints, 0..) |b, i| {
                if (std.mem.eql(u8, variant, b.name)) {
                    try medias.append(a, b.min);
                    bp = @max(bp, @as(u8, @intCast(i + 1)));
                    continue :variants;
                }
                if (std.mem.startsWith(u8, variant, "max-") and std.mem.eql(u8, variant[4..], b.name)) {
                    try medias.append(a, b.max);
                    vr = @max(vr, 2);
                    continue :variants;
                }
            }
            // `dark:` is opt-in through a `.dark` ancestor, the same strategy
            // shadcn uses, so a page can switch themes instead of following the
            // operating system. The ancestor also makes the dark declaration
            // outrank the base utility it overrides.
            if (std.mem.eql(u8, variant, "dark")) {
                try ancestors.appendSlice(a, ".dark ");
                vr = @max(vr, 1);
                continue :variants;
            }
            if (lookup(&media_variants, variant)) |m| {
                try medias.append(a, m);
                vr = @max(vr, 2);
                continue :variants;
            }
            if (lookup(&state_variants, variant)) |p| {
                try pseudo_classes.appendSlice(a, p);
                vr = @max(vr, 1);
                continue :variants;
            }
            if (lookup(&element_variants, variant)) |p| {
                pseudo_element = p;
                vr = @max(vr, 1);
                continue :variants;
            }
            if (std.mem.startsWith(u8, variant, "group-")) {
                if (lookup(&state_variants, variant["group-".len..])) |p| {
                    try ancestors.appendSlice(a, try std.fmt.allocPrint(a, ".group{s} ", .{p}));
                    vr = @max(vr, 1);
                    continue :variants;
                }
            }
            if (std.mem.startsWith(u8, variant, "peer-")) {
                if (lookup(&state_variants, variant["peer-".len..])) |p| {
                    try ancestors.appendSlice(a, try std.fmt.allocPrint(a, ".peer{s} ~ ", .{p}));
                    vr = @max(vr, 1);
                    continue :variants;
                }
            }
            return; // unknown variant → not a Norsa class
        }

        var selector: std.ArrayList(u8) = .empty;
        try selector.appendSlice(a, ancestors.items);
        try selector.append(a, '.');
        try appendEscaped(a, &selector, name);
        try selector.appendSlice(a, pseudo_classes.items);
        const base_end = selector.items.len;
        try selector.appendSlice(a, util.suffix);
        try selector.appendSlice(a, pseudo_element);
        if (util.alternate_suffix.len > 0) {
            const alternate = try std.fmt.allocPrint(a, "{s}{s}{s}", .{
                selector.items[0..base_end],
                util.alternate_suffix,
                pseudo_element,
            });
            try selector.append(a, ',');
            try selector.appendSlice(a, alternate);
        }

        var decls = util.decls;
        if (important) decls = try markImportant(a, decls);
        const is_generated_content = std.mem.eql(u8, pseudo_element, "::before") or std.mem.eql(u8, pseudo_element, "::after");
        if (is_generated_content and std.mem.indexOf(u8, decls, "content:") == null) {
            decls = try std.fmt.allocPrint(a, "content:\"\";{s}", .{decls});
        }

        var text: std.ArrayList(u8) = .empty;
        for (medias.items) |m| {
            try text.appendSlice(a, "@media ");
            try text.appendSlice(a, m);
            try text.append(a, '{');
        }
        try text.appendSlice(a, selector.items);
        try text.append(a, '{');
        try text.appendSlice(a, decls);
        try text.append(a, '}');
        for (medias.items) |_| try text.append(a, '}');
        try text.append(a, '\n');

        try self.rules.append(a, .{ .bp = bp, .vr = vr, .ur = util.rank, .index = self.rules.items.len, .text = text.items });

        if (util.extra.len > 0 and !self.seen.contains(util.extra)) {
            try self.seen.put(a, util.extra, {});
            const kf = try std.fmt.allocPrint(a, "{s}\n", .{util.extra});
            try self.rules.append(a, .{ .bp = 0, .vr = 0, .ur = 0, .index = self.rules.items.len, .text = kf });
        }
    }

    fn render(self: *Generator, gpa: Allocator, output: *std.ArrayList(u8)) !void {
        std.mem.sort(Rule, self.rules.items, {}, ruleLessThan);
        for (self.rules.items) |r| try output.appendSlice(gpa, r.text);
    }
};

// ───────────────────────────── public API ─────────────────────────────

const utilities_directive = "@import \"norsa-tw\";";
const preflight_directive = "@import \"norsa-tw/preflight\";";

const preflight_css =
    \\*,::before,::after{box-sizing:border-box;border-width:0;border-style:solid;border-color:#e5e7eb;}
    \\html{line-height:1.5;-webkit-text-size-adjust:100%;tab-size:4;font-family:ui-sans-serif,system-ui,sans-serif;}
    \\body{margin:0;line-height:inherit;}
    \\h1,h2,h3,h4,h5,h6{font-size:inherit;font-weight:inherit;}
    \\a{color:inherit;text-decoration:inherit;}
    \\b,strong{font-weight:bolder;}
    \\code,kbd,samp,pre{font-family:ui-monospace,SFMono-Regular,Menlo,Consolas,monospace;font-size:1em;}
    \\button,input,optgroup,select,textarea{font-family:inherit;font-size:100%;line-height:inherit;color:inherit;margin:0;padding:0;}
    \\button,select{text-transform:none;}
    \\button,[type='button'],[type='submit']{-webkit-appearance:button;background-color:transparent;background-image:none;}
    \\blockquote,dl,dd,h1,h2,h3,h4,h5,h6,hr,figure,p,pre{margin:0;}
    \\ol,ul,menu{list-style:none;margin:0;padding:0;}
    \\img,svg,video,canvas,audio,iframe,embed,object{display:block;vertical-align:middle;}
    \\img,video{max-width:100%;height:auto;}
    \\table{border-collapse:collapse;border-color:inherit;text-indent:0;}
    \\
;

const Imports = struct { utilities: bool = false, preflight: bool = false };

fn includesPreflight(imports: Imports) bool {
    return imports.utilities or imports.preflight;
}

fn scanImports(source: []const u8) Imports {
    var result = Imports{};
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (std.mem.eql(u8, trimmed, utilities_directive)) result.utilities = true;
        if (std.mem.eql(u8, trimmed, preflight_directive)) result.preflight = true;
    }
    return result;
}

pub fn currentHash(io: std.Io, allocator: std.mem.Allocator) !u64 {
    const css = try generate(io, allocator);
    defer allocator.free(css);
    return std.hash.Wyhash.hash(0, css);
}

// ───────────────────────────── stylesheet cache ─────────────────────────────

/// The stylesheet is requested many times a second while a project is open in
/// a browser: the hot reload poll fingerprints it and every `/_norsa.css`
/// request serves it. Regenerating walks every markup file under `src/` —
/// thousands of files with the bundled icon library — so the output is cached
/// behind a cheap identity check: the metadata (size, mtime) of every input
/// the output depends on, folded into one order-independent hash. A stat-only
/// walk answers "unchanged" in milliseconds where a rescan would read and
/// parse every file again, which is what made utility class edits feel like
/// they needed a page reload.
var cache_mutex: std.Io.Mutex = .init;
var cache_filled = false;
var cached_identity: u64 = 0;
var cached_output: []u8 = "";

/// Hashes the metadata of every input `generateUncached` reads: `src/layout.css`
/// and every markup file under `src/`. Per-file hashes are folded with XOR so
/// the result does not depend on readdir order; any added, removed, renamed or
/// edited file changes the fold.
fn sourceIdentity(io: std.Io, allocator: std.mem.Allocator) !u64 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var folded: u64 = 0;
    try foldFileIdentity(io, "src/layout.css", &folded);

    var src_dir = std.Io.Dir.cwd().openDir(io, "src", .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => {
            folded ^= std.hash.Wyhash.hash(0, "no src dir");
            return folded;
        },
        else => return err,
    };
    defer src_dir.close(io);

    var walker = try src_dir.walk(arena);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !isMarkupFile(entry.basename)) continue;
        const path = try std.fmt.allocPrint(arena, "src/{s}", .{entry.path});
        try foldFileIdentity(io, path, &folded);
    }
    return folded;
}

/// Folds one file's identity into `folded`: a present file hashes its path,
/// size and mtime; a missing file hashes its path behind a marker, so the
/// cache notices a file appearing or disappearing too.
fn foldFileIdentity(io: std.Io, path: []const u8, folded: *u64) !void {
    const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => {
            var hasher = std.hash.Wyhash.init(0);
            hasher.update("missing:");
            hasher.update(path);
            folded.* ^= hasher.final();
            return;
        },
        else => return err,
    };
    var hasher = std.hash.Wyhash.init(0);
    hasher.update("present:");
    hasher.update(path);
    hasher.update(std.mem.asBytes(&stat.size));
    hasher.update(std.mem.asBytes(&stat.mtime.nanoseconds));
    folded.* ^= hasher.final();
}

pub fn generate(io: std.Io, allocator: std.mem.Allocator) ![]u8 {
    cache_mutex.lockUncancelable(io);
    defer cache_mutex.unlock(io);

    const identity = try sourceIdentity(io, allocator);
    if (cache_filled and identity == cached_identity) {
        return allocator.dupe(u8, cached_output);
    }

    const output = try generateUncached(io, allocator);
    errdefer allocator.free(output);
    // The cache outlives any single request, so it owns its copy with the page
    // allocator every server thread shares, and hands out dupes per call.
    const owned = try std.heap.page_allocator.dupe(u8, output);
    allocator.free(output);
    if (cache_filled) std.heap.page_allocator.free(cached_output);
    cached_output = owned;
    cached_identity = identity;
    cache_filled = true;
    return allocator.dupe(u8, cached_output);
}

fn generateUncached(io: std.Io, allocator: std.mem.Allocator) ![]u8 {
    const stylesheet = std.Io.Dir.cwd().readFileAlloc(io, "src/layout.css", allocator, .limited(1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    defer if (stylesheet) |contents| allocator.free(contents);
    const imports = if (stylesheet) |contents| scanImports(contents) else Imports{};

    var src_dir = std.Io.Dir.cwd().openDir(io, "src", .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return allocator.dupe(u8, ""),
        else => return err,
    };
    defer src_dir.close(io);

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    var generator = Generator{ .arena = arena_state.allocator() };

    var output: std.ArrayList(u8) = .empty;
    errdefer output.deinit(allocator);
    if (includesPreflight(imports)) {
        try output.appendSlice(allocator, "/* Norsa preflight */\n");
        try output.appendSlice(allocator, preflight_css);
    }
    if (imports.utilities) try output.appendSlice(allocator, "/* Norsa utilities */\n");

    var walker = try src_dir.walk(allocator);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !isMarkupFile(entry.basename)) continue;
        const path = try std.fmt.allocPrint(allocator, "src/{s}", .{entry.path});
        defer allocator.free(path);
        const contents = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1024 * 1024));
        defer allocator.free(contents);
        if (imports.utilities) try generator.scan(contents);
    }
    if (imports.utilities) try generator.render(allocator, &output);

    if (stylesheet) |contents| {
        try appendCustomCss(allocator, &output, contents);
    }
    return try output.toOwnedSlice(allocator);
}

pub fn isStylesheetRequest(request_target: []const u8) bool {
    const path_end = std.mem.indexOfScalar(u8, request_target, '?') orelse request_target.len;
    return std.mem.eql(u8, request_target[0..path_end], "/_norsa.css");
}

fn isMarkupFile(path: []const u8) bool {
    const extension = std.fs.path.extension(path);
    return std.mem.eql(u8, extension, ".nsn") or std.mem.eql(u8, extension, ".html") or std.mem.eql(u8, extension, ".htm");
}

fn appendCustomCss(allocator: std.mem.Allocator, output: *std.ArrayList(u8), source: []const u8) !void {
    var cursor: usize = 0;
    while (cursor < source.len) {
        const line_end = std.mem.indexOfScalarPos(u8, source, cursor, '\n') orelse source.len;
        const line = source[cursor..line_end];
        if (!isNorsaImportDirective(line)) {
            try output.appendSlice(allocator, line);
            if (line_end < source.len) try output.append(allocator, '\n');
        }
        if (line_end == source.len) break;
        cursor = line_end + 1;
    }
}

fn isNorsaImportDirective(line: []const u8) bool {
    const trimmed = std.mem.trim(u8, line, " \t\r");
    return std.mem.eql(u8, trimmed, utilities_directive) or std.mem.eql(u8, trimmed, preflight_directive);
}

fn containsNorsaImport(source: []const u8) bool {
    return scanImports(source).utilities;
}

// ───────────────────────────── tests ─────────────────────────────

fn expectDecls(a: Allocator, class_name: []const u8, expected: []const u8) !void {
    const util = (try resolveUtility(a, class_name)) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(expected, util.decls);
}

test "class names inside bindings still generate their utilities" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var generator = Generator{ .arena = arena_state.allocator() };
    try generator.scan("<div class=\"py-3 {open ? 'block' : 'hidden'}\"></div>");

    var found_block = false;
    var found_hidden = false;
    var found_py3 = false;
    for (generator.rules.items) |rule| {
        if (std.mem.indexOf(u8, rule.text, ".block{") != null) found_block = true;
        if (std.mem.indexOf(u8, rule.text, ".hidden{") != null) found_hidden = true;
        if (std.mem.indexOf(u8, rule.text, ".py-3{") != null) found_py3 = true;
    }
    try std.testing.expect(found_block);
    try std.testing.expect(found_hidden);
    try std.testing.expect(found_py3);
}

test "utility classes in component script maps generate CSS" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var generator = Generator{ .arena = arena_state.allocator() };
    try generator.scan(
        \\<norsa:script>
        \\const variants = { primary: 'bg-blue-600 text-white hover:bg-blue-700', secondary: 'bg-slate-200 text-slate-900 hover:bg-slate-300' };
        \\const sizes = { md: 'h-10 px-4 text-sm', lg: 'h-12 px-6 text-base' };
        \\type variant = variants.default('primary');
        \\</norsa:script>
        \\<button class="{variant} {size}"></button>
    );

    var css: std.ArrayList(u8) = .empty;
    defer css.deinit(std.testing.allocator);
    try generator.render(std.testing.allocator, &css);
    try std.testing.expect(std.mem.indexOf(u8, css.items, ".bg-blue-600{") != null);
    try std.testing.expect(std.mem.indexOf(u8, css.items, ".hover\\:bg-blue-700:hover{") != null);
    try std.testing.expect(std.mem.indexOf(u8, css.items, ".h-12{") != null);
    try std.testing.expect(std.mem.indexOf(u8, css.items, ".px-6{") != null);
}

test "space utilities reach children of transparent conditional wrappers" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var generator = Generator{ .arena = arena_state.allocator() };
    try generator.scan("<div class=\"space-x-4\"><span data-n-i=\"c1.0\"><button></button></span><a></a></div>");

    var css: std.ArrayList(u8) = .empty;
    defer css.deinit(std.testing.allocator);
    try generator.render(std.testing.allocator, &css);
    try std.testing.expect(std.mem.indexOf(u8, css.items, ".space-x-4 > :not([hidden]) ~ :not([hidden]),.space-x-4 > :not([hidden]) ~ [data-n-i] > *{margin-left:1rem;}") != null);
}

test "utility declarations cover layout, spacing and typography" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try expectDecls(a, "flex", "display:flex;");
    try expectDecls(a, "px-4", "padding-left:1rem;padding-right:1rem;");
    try expectDecls(a, "gap-2", "gap:0.5rem;");
    try expectDecls(a, "gap-x-4", "column-gap:1rem;");
    try expectDecls(a, "text-2xl", "font-size:1.5rem;line-height:2rem;");
    try expectDecls(a, "-mt-2", "margin-top:calc(0.5rem * -1);");
    try expectDecls(a, "w-1/2", "width:50%;");
    try expectDecls(a, "h-screen", "height:100vh;");
    try expectDecls(a, "p-[10px]", "padding:10px;");
    try expectDecls(a, "z-[999]", "z-index:999;");
    try expectDecls(a, "opacity-50", "opacity:0.5;");
    try expectDecls(a, "grid-cols-3", "grid-template-columns:repeat(3,minmax(0,1fr));");
    try expectDecls(a, "grid-cols-[1fr_2fr]", "grid-template-columns:1fr 2fr;");
    try expectDecls(a, "max-w-xl", "max-width:36rem;");
    try std.testing.expect((try resolveUtility(a, "not-a-utility")) == null);
}

test "colors, opacity modifiers and borders" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try expectDecls(a, "bg-red-500", "background-color:#ef4444;");
    try expectDecls(a, "text-slate-700", "color:#334155;");
    try expectDecls(a, "bg-red-500/50", "background-color:rgb(239 68 68 / 0.5);");
    try expectDecls(a, "bg-[#fa0]", "background-color:#fa0;");
    try expectDecls(a, "border-t-2", "border-top-width:2px;border-top-style:solid;");
    try expectDecls(a, "border-blue-500", "border-color:#3b82f6;");
    try expectDecls(a, "rounded-t-lg", "border-top-left-radius:0.5rem;border-top-right-radius:0.5rem;");
    try expectDecls(a, "rounded-full", "border-radius:9999px;");
    try expectDecls(a, "ring-2", "box-shadow:0 0 0 2px var(--tw-ring-color,rgb(59 130 246 / 0.5));");
}

test "variants, important and ordering" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var generator = Generator{ .arena = arena.allocator() };
    try generator.scan("<div class=\"md:flex flex hover:bg-blue-500 !p-4 before:block\"></div><p class='flex text-lg'>ok</p>");
    var css: std.ArrayList(u8) = .empty;
    defer css.deinit(std.testing.allocator);
    try generator.render(std.testing.allocator, &css);
    const out = css.items;
    try std.testing.expect(std.mem.indexOf(u8, out, ".hover\\:bg-blue-500:hover{background-color:#3b82f6;}") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "@media (min-width:768px){.md\\:flex{display:flex;}}") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "padding:1rem !important;") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "::before{content:\"\";display:block;}") != null);
    // base rules come before media rules, and duplicates are emitted once
    const base = std.mem.indexOf(u8, out, ".flex{display:flex;}").?;
    const media = std.mem.indexOf(u8, out, "@media").?;
    try std.testing.expect(base < media);
    try std.testing.expectEqual(@as(?usize, null), std.mem.indexOfPos(u8, out, base + 1, ".flex{display:flex;}"));
}

test "gradients keep from before via before to" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var generator = Generator{ .arena = arena.allocator() };
    const directions = [_]Pair{
        .{ "bg-linear-to-t", "to top" },
        .{ "bg-linear-to-tr", "to top right" },
        .{ "bg-linear-to-r", "to right" },
        .{ "bg-linear-to-br", "to bottom right" },
        .{ "bg-linear-to-b", "to bottom" },
        .{ "bg-linear-to-bl", "to bottom left" },
        .{ "bg-linear-to-l", "to left" },
        .{ "bg-linear-to-tl", "to top left" },
    };
    for (directions) |direction| {
        const expected = try std.fmt.allocPrint(arena.allocator(), "background-image:linear-gradient({s} in oklab,var(--tw-gradient-stops));", .{direction[1]});
        try expectDecls(arena.allocator(), direction[0], expected);
    }
    try expectDecls(arena.allocator(), "bg-gradient-to-r", "background-image:linear-gradient(to right,var(--tw-gradient-stops));");
    try generator.scan("<div class=\"to-blue-500 via-white from-red-500 bg-linear-to-r\"></div>");
    var css: std.ArrayList(u8) = .empty;
    defer css.deinit(std.testing.allocator);
    try generator.render(std.testing.allocator, &css);
    const from = std.mem.indexOf(u8, css.items, "--tw-gradient-from:#ef4444").?;
    const via = std.mem.indexOf(u8, css.items, "var(--tw-gradient-from),#ffffff").?;
    const to = std.mem.indexOf(u8, css.items, "--tw-gradient-to:#3b82f6").?;
    try std.testing.expect(from < via and via < to);
    try std.testing.expect(std.mem.indexOf(u8, css.items, "background-image:linear-gradient(to right in oklab,var(--tw-gradient-stops));") != null);
}

test "markup extension filter accepts only supported src templates" {
    try std.testing.expect(isMarkupFile("page.nsn"));
    try std.testing.expect(isMarkupFile("index.html"));
    try std.testing.expect(isMarkupFile("old.htm"));
    try std.testing.expect(!isMarkupFile("styles.css"));
    try std.testing.expect(!isMarkupFile("script.js"));
}

test "custom stylesheet consumes Norsa import and keeps other CSS" {
    const allocator = std.testing.allocator;
    var css: std.ArrayList(u8) = .empty;
    defer css.deinit(allocator);
    try appendCustomCss(allocator, &css, "@import \"norsa-tw\";\n\nh1 { color: red; }\n");
    try std.testing.expectEqualStrings("\nh1 { color: red; }\n", css.items);
}

test "Norsa import directive toggles utility generation" {
    try std.testing.expect(containsNorsaImport("@import \"norsa-tw\";\n"));
    try std.testing.expect(!containsNorsaImport("h1 { color: red; }\n"));
    const utilities = scanImports("@import \"norsa-tw\";\n");
    const preflight_only = scanImports("@import \"norsa-tw/preflight\";\n");
    try std.testing.expect(preflight_only.preflight);
    try std.testing.expect(includesPreflight(utilities));
    try std.testing.expect(includesPreflight(preflight_only));
    try std.testing.expect(!includesPreflight(.{}));
}

test "stylesheet endpoint matches path without query string" {
    try std.testing.expect(isStylesheetRequest("/_norsa.css"));
    try std.testing.expect(isStylesheetRequest("/_norsa.css?v=1"));
    try std.testing.expect(!isStylesheetRequest("/norsa.css"));
}

test "dark variants are opt-in through a .dark ancestor, not the OS preference" {
    // `dark:` deliberately left the media-query table: an app that relied on
    // the operating system going dark now has to put `.dark` on an ancestor.
    try std.testing.expect(lookup(&media_variants, "dark") == null);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var generator = Generator{ .arena = arena_state.allocator() };
    try generator.scan("<div class=\"dark:bg-slate-950 dark:hover:text-slate-50 md:dark:bg-slate-900\"></div>");

    var css: std.ArrayList(u8) = .empty;
    defer css.deinit(std.testing.allocator);
    try generator.render(std.testing.allocator, &css);

    try std.testing.expect(std.mem.indexOf(u8, css.items, ".dark .dark\\:bg-slate-950{background-color:#020617;}") != null);
    // Ancestor variants stack with the ones written after them.
    try std.testing.expect(std.mem.indexOf(u8, css.items, ".dark .dark\\:hover\\:text-slate-50:hover{") != null);
    try std.testing.expect(std.mem.indexOf(u8, css.items, "@media (min-width:768px){.dark .md\\:dark\\:bg-slate-900{background-color:#0f172a;}}") != null);
    // No `@media (prefers-color-scheme: dark)` block is produced for any of them.
    try std.testing.expect(std.mem.indexOf(u8, css.items, "prefers-color-scheme") == null);
}
