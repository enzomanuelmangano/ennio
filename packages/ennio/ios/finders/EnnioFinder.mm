//
// EnnioFinder.mm
//
// Recursive UIView walk + weak-ref cache. The walk visits ALL subviews
// regardless of `isAccessibilityElement` (which XCTest respects but
// in-process tools don't have to). This is the architectural advantage
// over WDA-based tools — sees views the accessibility daemon hides.
//
// Cache stores NSMapTable<NSString*, UIView*> with weak values: when
// the UIView deallocates the entry vanishes automatically. Cache is
// invalidated wholesale by clear_state; otherwise it grows with usage
// and self-prunes via the weak-ref mechanism.
//

#import "EnnioFinder.h"
#import "EnnioBootstrap.h"
#import "EnnioTestIDIndex.h"

static NSMapTable<NSString *, UIView *> *g_cache;
static dispatch_once_t g_cacheOnce;

static void ensureCache(void) {
    dispatch_once(&g_cacheOnce, ^{
        g_cache = [NSMapTable strongToWeakObjectsMapTable];
    });
}

static UIView *_Nullable cacheLookup(NSString *testID) {
    ensureCache();
    UIView *view = nil;
    @synchronized(g_cache) {
        view = [g_cache objectForKey:testID];
    }
    if (!view) return nil;
    // Validate: still attached + identifier still matches. If not,
    // remove from cache and report miss.
    if (!view.window) {
        @synchronized(g_cache) { [g_cache removeObjectForKey:testID]; }
        return nil;
    }
    if (![view.accessibilityIdentifier isEqualToString:testID]) {
        @synchronized(g_cache) { [g_cache removeObjectForKey:testID]; }
        return nil;
    }
    return view;
}

static void cacheStore(NSString *testID, UIView *view) {
    ensureCache();
    @synchronized(g_cache) {
        [g_cache setObject:view forKey:testID];
    }
}

// Recursive walk. Returns the first matching view found via DFS.
// Visits ALL subviews — `isAccessibilityElement` is intentionally NOT
// respected (in-process advantage).
static UIView *_Nullable walkByID(UIView *root, NSString *testID) {
    if (!root) return nil;
    if ([root.accessibilityIdentifier isEqualToString:testID]) return root;
    for (UIView *sub in root.subviews) {
        UIView *match = walkByID(sub, testID);
        if (match) return match;
    }
    return nil;
}

// Whether the view (or a near ancestor) is interactive — UIControl,
// UIButton, has a tap recognizer, or is an accessibility button trait.
// Used to break ties when multiple views match the same text: a tab
// bar item beats a header label.
static BOOL isInsideNavigationBar(UIView *v) {
    for (UIView *a = v.superview; a; a = a.superview) {
        if ([a isKindOfClass:UINavigationBar.class]) return YES;
    }
    return NO;
}

static BOOL isInteractive(UIView *v) {
    if (!v) return NO;
    // Views inside UINavigationBar are not user-tap targets. iOS 26
    // wraps the title in UINavigationBarTitleControl (a UIControl) and
    // private subviews carry GRs/traits for scroll-to-top, large-title
    // collapse etc. Suppress ALL interactive signals except UIButton —
    // actual bar-button items (Back, right items) are UIButton
    // subclasses and must stay interactive.
    BOOL inNavBar = isInsideNavigationBar(v);
    UIView *cur = v;
    for (int hop = 0; hop < 4 && cur; hop++, cur = cur.superview) {
        if (cur.userInteractionEnabled) {
            if ([cur isKindOfClass:UIButton.class]) return YES;
            if (!inNavBar && [cur isKindOfClass:UIControl.class]) return YES;
            if (!inNavBar) {
                for (UIGestureRecognizer *g in cur.gestureRecognizers) {
                    if (g.isEnabled) return YES;
                }
                UIAccessibilityTraits t = cur.accessibilityTraits;
                if ((t & UIAccessibilityTraitButton) || (t & UIAccessibilityTraitLink)) return YES;
            }
            NSString *cls = NSStringFromClass([cur class]);
            if ([cls hasSuffix:@"GestureHandlerButton"]) return YES;
            if ([cls hasSuffix:@"RCTSinglelineTextInputView"]) return YES;
            if ([cls hasSuffix:@"RCTMultilineTextInputView"]) return YES;
        }
    }
    return NO;
}

// Try to read a view's visible text via any reasonable mechanism. RN's
// RCTText (rendered <Text> component) is a plain UIView subclass — not
// a UILabel — and exposes its content via `.attributedText` or `.text`.
// Use KVC with @try so missing keys don't crash; covers RCTText,
// RCTBaseText, RCTParagraphComponentView (Fabric), RCTTextView, and
// any other custom view that defines a `text` property.
// KVC on a key a class doesn't have throws NSUndefinedKeyException — and
// most views (every plain RN container) have neither `text` nor
// `attributedText`, so each text find threw and caught two exceptions per
// view: ~130us each, ~95% of a find's cost on a 250-view screen. Remember,
// per class and key, that the lookup throws, and skip it from then on. The
// first lookup is the same KVC as before, so what is read is unchanged.
static id _Nullable kvcValueOrNil(UIView *v, NSString *key) {
    static NSMutableSet<NSString *> *throwing;
    if (!throwing) throwing = [NSMutableSet new];
    NSString *k = [NSString stringWithFormat:@"%@.%@", NSStringFromClass(v.class), key];
    if ([throwing containsObject:k]) return nil;
    @try {
        return [v valueForKey:key];
    } @catch (NSException *e) {
        // Only "this class has no such key" is a property of the class; any
        // other exception (a getter failing in one state) is not remembered.
        if ([e.name isEqualToString:NSUndefinedKeyException]) [throwing addObject:k];
        return nil;
    } @catch (...) {
        return nil;
    }
}

static NSString *_Nullable readAnyText(UIView *v) {
    for (NSString *key in @[ @"text", @"attributedText" ]) {
        id raw = kvcValueOrNil(v, key);
        if ([raw isKindOfClass:NSString.class]) return (NSString *)raw;
        if ([raw isKindOfClass:NSAttributedString.class]) return [(NSAttributedString *)raw string];
    }
    return nil;
}

// Maestro semantics: `tapOn: text: 'X'` matches any view whose visible
// or accessible text CONTAINS X. Exact-equals fails when the
// surrounding text is decorated — e.g. `accessibilityLabel = "Cart"`
// becomes "Cart, tab, 3 of 5" for UITabBarItem children on iOS, and
// React Native sometimes attaches role/state suffixes.
//
// Match priority:
//   1. exact equality on accessibilityLabel / value / UILabel.text /
//      UIButton.title — preferred when there is a clean match
//   2. substring `containsString:` on the same fields — caught by the
//      collectByText caller via this same predicate
//   3. KVC text fallback for RCTText and friends (RN <Text> view)
// Returns 2 for exact match, 1 for substring match, 0 for no match.
// Both arms use case-insensitive comparison — Maestro's text matcher
// is case-insensitive and many apps re-case labels via text-transform
// (a UILabel rendering "ORDERS" still wants to match selector
// "Orders"). The two-tier rank prefers exact-match views over
// substring matches (a `tapOn text: "Profile"` should hit the tab,
// not the "Edit Profile" cell that substring-matches in a settings
// list).
static BOOL strContainsCI(NSString *haystack, NSString *needle) {
    if (!haystack.length || !needle.length) return NO;
    return [haystack rangeOfString:needle options:NSCaseInsensitiveSearch].location != NSNotFound;
}

// Whether the CURRENT text find treats its selector as a regex. The CLI is the
// single source of truth — it computes isRegexText once and passes the `regex`
// flag on find_by_text / find_ax_by_text; the finder used to RE-derive this
// with its own metachar scan (looksLikeRegex), a second definition that could
// silently diverge from the CLI's. Set once at the find entry (single-threaded,
// main-thread finder), read by the matchers below.
static BOOL g_textSelectorIsRegex = NO;
// The pattern's only metacharacter is `.` ("Don.t allow", "v1.2", "a@b.com").
// That is usually literal text, so its wildcard reading must cover the whole
// label, as in Maestro: "1.5" must not match inside "Total 1250".
static BOOL g_textSelectorWholeOnly = NO;

static void setTextSelectorMode(NSString *text, BOOL regex) {
    g_textSelectorIsRegex = regex;
    NSCharacterSet *meta =
        [NSCharacterSet characterSetWithCharactersInString:@"[]{}()|\\^$+?*"];
    g_textSelectorWholeOnly = regex && text.length &&
        [text rangeOfCharacterFromSet:meta].location == NSNotFound;
}

// Maestro relative selector (below / above / leftOf / rightOf) for the
// current text find: the anchor's window rect, set by the handler from the
// CLI's resolved anchor. 0 = none.
typedef NS_ENUM(NSInteger, EnnioRelationKind) {
    EnnioRelationNone = 0,
    EnnioRelationBelow,
    EnnioRelationAbove,
    EnnioRelationLeftOf,
    EnnioRelationRightOf,
};
static EnnioRelationKind g_relationKind = EnnioRelationNone;
static CGRect g_relationAnchor;
// Leaf find: return the matched view itself, not its interactive ancestor.
// A relative selector's anchor is measured on its own bounds (Maestro): the
// promoted ancestor of an "Option A" segment is the whole segmented control.
static BOOL g_textFindLeaf = NO;

// Distance from the anchor along the relation's axis, or -1 when the
// window rect is not on that side of it (edges, 1pt tolerance — Maestro's
// below is "top at or under the anchor's bottom", likewise for the rest).
static CGFloat relationDistance(CGRect r) {
    const CGFloat tol = 1;
    CGRect a = g_relationAnchor;
    switch (g_relationKind) {
        case EnnioRelationBelow:
            return CGRectGetMinY(r) >= CGRectGetMaxY(a) - tol ? CGRectGetMinY(r) - CGRectGetMaxY(a) : -1;
        case EnnioRelationAbove:
            return CGRectGetMaxY(r) <= CGRectGetMinY(a) + tol ? CGRectGetMinY(a) - CGRectGetMaxY(r) : -1;
        case EnnioRelationLeftOf:
            return CGRectGetMaxX(r) <= CGRectGetMinX(a) + tol ? CGRectGetMinX(a) - CGRectGetMaxX(r) : -1;
        case EnnioRelationRightOf:
            return CGRectGetMinX(r) >= CGRectGetMaxX(a) - tol ? CGRectGetMinX(r) - CGRectGetMaxX(a) : -1;
        default:
            return 0;
    }
}

// Compiled selector regexes, keyed by pattern. A text find tests the same
// pattern against every label in the tree — compiling it per comparison
// made each find_by_text cost tens of ms on a large screen. An invalid
// pattern caches NSNull (no match, as before). Main thread only.
static NSRegularExpression *_Nullable cachedSelectorRegex(NSString *pattern) {
    static NSMutableDictionary<NSString *, id> *cache;
    if (!cache) cache = [NSMutableDictionary new];
    id hit = cache[pattern];
    if (hit) return hit == NSNull.null ? nil : hit;
    if (cache.count > 256) [cache removeAllObjects];
    NSRegularExpression *re = [NSRegularExpression
        regularExpressionWithPattern:pattern
                             options:NSRegularExpressionCaseInsensitive
                               error:nil];
    cache[pattern] = re ?: (id)NSNull.null;
    return re;
}

// YES when the pattern covers the whole label, not just a part of it.
static BOOL regexMatchesWholeCI(NSString *haystack, NSString *pattern) {
    if (!haystack.length || !pattern.length) return NO;
    // The wrapped pattern is kept between calls: this runs for every label.
    static NSString *lastPattern, *lastWrapped;
    if (![lastPattern isEqualToString:pattern]) {
        lastPattern = [pattern copy];
        lastWrapped = [NSString stringWithFormat:@"\\A(?:%@)\\z", pattern];
    }
    NSRegularExpression *re = cachedSelectorRegex(lastWrapped);
    if (!re) return NO;
    return [re firstMatchInString:haystack options:0 range:NSMakeRange(0, haystack.length)] != nil;
}

static BOOL regexMatchCI(NSString *haystack, NSString *pattern) {
    if (!haystack.length || !pattern.length) return NO;
    NSRegularExpression *re = cachedSelectorRegex(pattern);
    if (!re) return NO;
    NSRange r = [re rangeOfFirstMatchInString:haystack options:0 range:NSMakeRange(0, haystack.length)];
    return r.location != NSNotFound;
}

// Literal match is primary; the regex interpretation is a fallback. A
// selector whose metacharacters are actually literal — e.g.
// "Change position (left)", where "(left)" reads as a regex group but the
// on-screen label has real parentheses — resolves by its literal text,
// while a genuine pattern ("users[,]? or feeds") still matches via regex.
static BOOL strContainsOrRegex(NSString *haystack, NSString *needle) {
    if (!haystack.length || !needle.length) return NO;
    if (strContainsCI(haystack, needle)) return YES;
    if (g_textSelectorIsRegex) {
        return g_textSelectorWholeOnly ? regexMatchesWholeCI(haystack, needle)
                                        : regexMatchCI(haystack, needle);
    }
    return NO;
}

static BOOL strEqualsOrRegex(NSString *a, NSString *b) {
    if (!a || !b) return NO;
    if ([a caseInsensitiveCompare:b] == NSOrderedSame) return YES;
    if (g_textSelectorIsRegex) return regexMatchesWholeCI(a, b);
    return NO;
}

// UIKit decorates tab-bar items and similar controls with comma-
// separated metadata in their accessibilityLabel:
//   "Profile, Tab, 4 of 5, selected"
// Strip the trailing metadata so the first segment ("Profile") can be
// compared as an exact match — otherwise the tab-bar item loses to a
// "Edit Profile" cell that substring-matches "Profile" on a settings
// screen below it in the hierarchy.
static NSString *primarySegment(NSString *s) {
    if (!s.length) return s;
    NSRange r = [s rangeOfString:@", "];
    if (r.location == NSNotFound) return s;
    return [s substringToIndex:r.location];
}

// 3 = the label is literally the selector, 2 = the regex covers the whole
// label, 1 = the selector is only part of the label, 0 = no match. Literal
// first: with tapOn "hello@a.com", the row "hello@a.com" must beat the
// smaller icon labelled "Remove hello@a.com".
static int stringMatchRank(NSString *s, NSString *text) {
    if (!s.length) return 0;
    if ([s caseInsensitiveCompare:text] == NSOrderedSame) return 3;
    if (strEqualsOrRegex(s, text)) return 2;
    return strContainsOrRegex(s, text) ? 1 : 0;
}

static int viewTextMatchRank(UIView *v, NSString *text) {
    NSString *aLabel = v.accessibilityLabel;
    NSString *aValue = v.accessibilityValue;
    int rank = MAX(stringMatchRank(aLabel, text), stringMatchRank(aValue, text));
    if (rank == 3) return rank;
    rank = MAX(rank, stringMatchRank(primarySegment(aLabel), text));
    rank = MAX(rank, stringMatchRank(primarySegment(aValue), text));
    if (rank == 3) return rank;
    if ([v isKindOfClass:UILabel.class]) {
        rank = MAX(rank, stringMatchRank(((UILabel *)v).text, text));
    }
    if ([v isKindOfClass:UIButton.class]) {
        NSString *title = [(UIButton *)v titleForState:UIControlStateNormal];
        rank = MAX(rank, stringMatchRank(title, text));
    }
    if (rank == 3) return rank;
    return MAX(rank, stringMatchRank(readAnyText(v), text));
}

static BOOL viewMatchesText(UIView *v, NSString *text) {
    return viewTextMatchRank(v, text) > 0;
}

// Collect every matching view (preorder DFS). Used to pick the best
// candidate — interactive views beat plain text labels.
static void collectByText(UIView *root, NSString *text, NSMutableArray<UIView *> *out) {
    if (!root) return;
    // Nothing under a hidden or fully transparent view can be on screen
    // (viewIsLikelyOnScreen rejects every descendant), so don't walk it:
    // apps keep whole screens mounted and hidden (inactive tabs, stacked
    // routes), and visiting them dominated the cost of every text find.
    if (root.hidden || root.alpha < 0.01) return;
    if (viewMatchesText(root, text)) [out addObject:root];
    for (UIView *sub in root.subviews) collectByText(sub, text, out);
}

// Topmost-VC helpers — duplicated from EnnioTestIDIndex.mm because
// they're file-local statics there and we want the same semantics for
// text-based finds. When a modal sheet is up, find_by_text must not
// return a view that lives in the underlying scene's VC subtree
// (e.g. the bottom tab bar's "Search" button hidden behind a
// BottomSheet "Add people to list" modal — its label still matches
// but its host VC is the underlying tab controller, not the sheet).
static UIViewController *_Nullable finderHostingVC(UIView *v) {
    UIResponder *r = v;
    while (r) {
        r = r.nextResponder;
        if ([r isKindOfClass:UIViewController.class]) return (UIViewController *)r;
    }
    return nil;
}

static UIViewController *_Nullable finderTopmostPresentedVC(void) {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        UIWindowScene *ws = (UIWindowScene *)scene;
        UIWindow *keyWin = nil;
        for (UIWindow *w in ws.windows) {
            if (w.isKeyWindow) { keyWin = w; break; }
        }
        if (!keyWin) continue;
        UIViewController *vc = keyWin.rootViewController;
        while (vc.presentedViewController && !vc.presentedViewController.isBeingDismissed) {
            vc = vc.presentedViewController;
        }
        return vc;
    }
    return nil;
}

static BOOL finderVCInTopmost(UIViewController *vc, UIViewController *topmost) {
    if (!vc || !topmost) return YES; // fail-open
    if (vc == topmost) return YES;
    UIView *topView = topmost.view;
    UIView *probe = vc.view;
    while (probe) {
        if (probe == topView) return YES;
        probe = probe.superview;
    }
    return NO;
}

// Coarse on-screen check used by walkByText to skip transient/hidden
// view-tree clones (UINavigationBar pre-renders 2 copies of every
// title during transitions; only one is actually on screen).
static BOOL viewIsLikelyOnScreen(UIView *v) {
    if (!v) return NO;
    if (!v.window) return NO;
    if (v.hidden) return NO;
    if (v.alpha < 0.05) return NO;
    // accessibilityElementsHidden (RN's accessibilityElementsHidden /
    // importantForAccessibility="no-hide-descendants") removes the subtree
    // from the accessibility tree XCTest — and so Maestro — reads. Apps use
    // it for content that is mounted but not yet shown (a copy block fading
    // in under pointerEvents="none"); matching it reports text as visible
    // before it is, and taps it before it takes touches.
    if (v.accessibilityElementsHidden) return NO;
    for (UIView *p = v.superview; p; p = p.superview) {
        if (p.hidden) return NO;
        if (p.alpha < 0.05) return NO;
        if (p.accessibilityElementsHidden) return NO;
    }
    CGRect winRect = [v.window convertRect:v.bounds fromView:v];
    if (winRect.size.width <= 0 || winRect.size.height <= 0) return NO;
    return !CGRectIsEmpty(CGRectIntersection(winRect, v.window.bounds));
}

// Compute on-screen window-space area for a view. Used to break ties
// between multiple exact-match candidates — prefer the smaller view,
// which is almost always the inner element a human reader would tap
// (the UILabel "Description" rather than the wrapping TextField that
// also exposes "Description" as its accessibilityLabel).
static CGFloat viewWindowArea(UIView *v) {
    if (!v || !v.window) return CGFLOAT_MAX;
    CGRect r = [v.window convertRect:v.bounds fromView:v];
    if (r.size.width <= 0 || r.size.height <= 0) return CGFLOAT_MAX;
    return r.size.width * r.size.height;
}

static UIView *_Nullable promoteToInteractiveAncestor(UIView *v);

// YES when a tap at the view's window-space center would actually reach
// the button it belongs to. The discriminator that separates the visible
// match from a stale duplicate: a JS-stack (createStackNavigator) keeps
// the previous screen MOUNTED and translated off behind the pushed one,
// so the same label exists twice — once on the top screen and once off
// to the side, covered. A real finger only reaches the top one.
static BOOL viewIsFrontmostAtCenter(UIView *v) {
    UIWindow *w = v.window;
    if (!w) return NO;
    CGRect win = [w convertRect:v.bounds fromView:v];
    if (win.size.width <= 0 || win.size.height <= 0) return NO;
    CGPoint c = CGPointMake(CGRectGetMidX(win), CGRectGetMidY(win));
    if (!CGRectContainsPoint(w.bounds, c)) return NO; // center off-screen
    UIView *hit = [w hitTest:c withEvent:nil];
    if (!hit) return NO;
    // The interactive button v belongs to (v itself when it's already the
    // button; the wrapping Pressable when v is its inner label). A tap at
    // v's center reaches it iff the frontmost view there lies within that
    // button's subtree (hit == target or a descendant of it). When another
    // screen covers v, hit lands in a different subtree — or on a shared
    // root container that is an ANCESTOR of target, never a descendant —
    // so the walk never reaches target and the tap is correctly rejected.
    UIView *target = promoteToInteractiveAncestor(v) ?: v;
    for (UIView *p = hit; p; p = p.superview) if (p == target) return YES;
    return NO;
}

static UIView *_Nullable bestFrom(NSArray<UIView *> *list) {
    if (list.count == 0) return nil;
    if (list.count == 1) return list.firstObject;
    // Prefer a candidate a tap would actually reach (frontmost at its
    // center) over one covered by the top screen — otherwise a stack-
    // pushed-away previous screen's duplicate label outranks the visible
    // one (auth-flow: Home's "Sign out", slid to x=-96 behind Chat, won
    // over Chat's). Within the chosen set, tie-break by smallest area —
    // Maestro-equivalent semantics where text-targeted taps hit the
    // narrowest matching element rather than a wrapping container.
    UIView *best = nil;
    CGFloat bestArea = CGFLOAT_MAX;
    UIView *bestAny = nil;
    CGFloat bestAnyArea = CGFLOAT_MAX;
    for (UIView *v in list) {
        CGFloat a = viewWindowArea(v);
        if (a < bestAnyArea) {
            bestAnyArea = a;
            bestAny = v;
        }
        if (viewIsFrontmostAtCenter(v) && a < bestArea) {
            bestArea = a;
            best = v;
        }
    }
    // Fall back to smallest-area when nothing is frontmost (e.g. the
    // match sits under a touch-forwarding transparent overlay): the
    // prior behaviour, so no regression for the single-screen case.
    return best ?: bestAny ?: list.firstObject;
}

// When `walkByText` lands on a UILabel / RCTText whose parent is the
// real tappable container (RN Pressable, RNGH GestureHandlerButton,
// expo-router tab-bar item with a Liquid-Glass blur backdrop), tapping
// the label rect doesn't hit-test inside the button's hit slop AND
// some glass-effect host views don't forward touches up the responder
// chain — the press never fires. Walk up to the nearest interactive
// ancestor (Pressable, UIControl, view with a Tap recognizer, or
// view with UIAccessibilityTraitButton/Link) and return THAT view's
// rect instead. Falls back to the original view when no ancestor
// qualifies.
static UIView *_Nullable promoteToInteractiveAncestorImpl(UIView *v);
static UIView *_Nullable promoteToInteractiveAncestor(UIView *v) {
    return g_textFindLeaf ? v : promoteToInteractiveAncestorImpl(v);
}
static UIView *_Nullable promoteToInteractiveAncestorImpl(UIView *v) {
    if (!v) return nil;
    // The matched view itself already qualifies — return as-is.
    if (isInteractive(v) &&
        ![v isKindOfClass:UILabel.class] &&
        ![NSStringFromClass([v class]) hasPrefix:@"RCTText"] &&
        ![NSStringFromClass([v class]) hasPrefix:@"RCTParagraph"]) {
        return v;
    }
    // Cap promotion by area: don't return an ancestor whose window-
    // space area is more than 25× the matched view's area. Without
    // a cap, an outer drag-gesture container (e.g. a bottom-sheet's
    // pan-to-dismiss handler wrapping all rows) wins over the per-row
    // Pressable, and the tap lands on whatever row happens to
    // intersect the cached center. The 25× threshold allows realistic
    // label→button promotions (iOS 26 liquid-glass tab labels are
    // ~10× smaller than their interactive tab button; bsky's Link
    // wrapping a Text node is ~15× larger) while still rejecting
    // whole-screen drag containers (typically 60×+ vs an inner row).
    CGFloat baseArea = viewWindowArea(v);
    CGFloat areaCap = (baseArea > 0 && baseArea < CGFLOAT_MAX) ? baseArea * 25.0 : CGFLOAT_MAX;
    UIView *cur = v.superview;
    for (int hop = 0; hop < 6 && cur; hop++, cur = cur.superview) {
        if (!cur.userInteractionEnabled) continue;
        // A scroll view is never THE tappable control — it scrolls. Its
        // private touch recognizers (UIScrollViewDelayedTouchesBegan…,
        // knob long-press) are not "this is a button" signals, and
        // promoting to one re-centers the tap on the container (bsky
        // home pager tab bar). The real Pressable, when present, sits
        // at an earlier hop and wins before we ever reach the scroller.
        if ([cur isKindOfClass:UIScrollView.class]) continue;
        if (viewWindowArea(cur) > areaCap) return v;
        if ([cur isKindOfClass:UISegmentedControl.class]) return v;
        if ([cur isKindOfClass:UIControl.class]) return cur;
        if ([cur isKindOfClass:UIButton.class]) return cur;
        for (UIGestureRecognizer *g in cur.gestureRecognizers) {
            if (!g.isEnabled) continue;
            // Pan/pinch recognizers mean "this container scrolls/zooms",
            // not "this is the tappable control". Promoting to a scroll
            // view re-centers the tap on the CONTAINER — bsky's home
            // pager: "Feeds ✨" label promoted to the full-width
            // RCTCustomScrollView tab bar, tap fired at x=center on the
            // divider between the two tabs and the pager never switched.
            if ([g isKindOfClass:UIPanGestureRecognizer.class]) continue;
            if ([g isKindOfClass:UIPinchGestureRecognizer.class]) continue;
            return cur;
        }
        UIAccessibilityTraits t = cur.accessibilityTraits;
        if ((t & UIAccessibilityTraitButton) || (t & UIAccessibilityTraitLink)) return cur;
        NSString *cls = NSStringFromClass([cur class]);
        if ([cls hasSuffix:@"GestureHandlerButton"]) return cur;
    }
    return v;
}

static UIView *_Nullable walkByTextEx(UIView *root, NSString *text, BOOL relaxed);

static UIView *_Nullable walkByText(UIView *root, NSString *text) {
    return walkByTextEx(root, text, NO);
}

static UIView *_Nullable walkByTextEx(UIView *root, NSString *text, BOOL relaxed) {
    if (!root) return nil;
    NSMutableArray<UIView *> *matches = [NSMutableArray new];
    collectByText(root, text, matches);
    UIViewController *topmost = relaxed ? nil : finderTopmostPresentedVC();
    // Bucket candidates by selection-priority tier, then within each
    // tier pick the smallest. Without the size tie-break, an oversized
    // TextField wrapper whose a11y label equals "Description" outranks
    // the actual UILabel above it — a tap meant to defocus the field
    // re-focuses it instead, and the iOS edit-menu popover never
    // dismisses (blocks the next Save tap).
    //
    // Adds a topmost-VC filter: when a modal is presented, only
    // accept candidates whose host VC is the topmost. Without this,
    // a tab bar button labelled "Search" hidden behind a
    // BottomSheet outranks the sheet's search input field — the tap
    // fires at the bottom tab bar coord, lands on the sheet backdrop
    // at that point, and dismisses the sheet.
    if (g_relationKind != EnnioRelationNone) {
        // Relative selector: only on-screen matches on the anchor's side
        // count, and the nearest one wins (Maestro sorts by distance). No
        // off-screen fallback — that would ignore the relation.
        UIView *best = nil;
        CGFloat bestDist = CGFLOAT_MAX;
        for (UIView *v in matches) {
            if (!viewIsLikelyOnScreen(v)) continue;
            if (!finderVCInTopmost(finderHostingVC(v), topmost)) continue;
            CGRect r = [v.window convertRect:v.bounds fromView:v];
            CGFloat d = relationDistance(r);
            if (d < 0) continue;
            if (d < bestDist || (d == bestDist && best &&
                                 r.size.width * r.size.height <
                                     best.bounds.size.width * best.bounds.size.height)) {
                best = v;
                bestDist = d;
            }
        }
        return best ? promoteToInteractiveAncestor(best) : nil;
    }
    // Best rank first (literal, whole-label regex); within a rank, controls
    // before plain views. Partial matches come last, ranks no longer apart.
    NSMutableArray<UIView *> *tiers[6];
    for (int i = 0; i < 6; i++) tiers[i] = [NSMutableArray new];
    for (UIView *v in matches) {
        if (!viewIsLikelyOnScreen(v)) continue;
        if (!finderVCInTopmost(finderHostingVC(v), topmost)) continue;
        BOOL inter = isInteractive(v);
        int rank = viewTextMatchRank(v, text);
        if (rank >= 2) {
            int base = rank == 3 ? 0 : 2;
            if (inter) [tiers[base] addObject:v];
            [tiers[base + 1] addObject:v];
        }
        if (inter) [tiers[4] addObject:v];
        [tiers[5] addObject:v];
    }
    for (int i = 0; i < 6; i++) {
        UIView *r = bestFrom(tiers[i]);
        if (r) return promoteToInteractiveAncestor(r);
    }
    return matches.firstObject;
}

// Walk every UIWindow of every UIWindowScene — modal sheets and alerts
// live in their own UIWindow. Returns the first match across all.
//
// Drops the hidden filter: iOS 26 UISheetPresentationController hosts
// its content in a window with hidden=NO but isAttachedToScene=NO, and
// some keyboard / system-level windows report hidden=YES while
// still rendering their content (and crucially, while still being the
// only place a presented sheet's RN content lives).
//
// Also walks each window's rootViewController's presentation chain so
// modally-presented VCs whose .view is intentionally detached from
// the window's subview hierarchy (UIPresentationController owns the
// container view) are still searched.
static UIView *_Nullable walkAllWindows(BOOL (^matcher)(UIView *)) {
    NSMutableArray<UIWindow *> *windows = [NSMutableArray new];
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *w in ((UIWindowScene *)scene).windows) {
            [windows addObject:w];
        }
    }
    // Helper: walk a view subtree + every presented VC chain rooted at
    // its rootViewController, returning the first matching view.
    UIView * (^walkSubtree)(UIView *) = ^UIView *(UIView *root) {
        NSMutableArray<UIView *> *stack = [NSMutableArray new];
        [stack addObject:root];
        while (stack.count) {
            UIView *v = stack.lastObject;
            [stack removeLastObject];
            if (matcher(v)) return v;
            for (UIView *sub in v.subviews) [stack addObject:sub];
        }
        return nil;
    };

    // Iterate top-down (last-presented first) so an alert beats a
    // covered view of the same testID.
    for (UIWindow *w in windows.reverseObjectEnumerator) {
        UIView *m = walkSubtree(w);
        if (m) return m;
        // Walk the rootVC's presented-VC chain. UISheetPresentationController
        // adds the sheet view to its container, which may not be a subview
        // of the window if iOS routes through a private host view.
        UIViewController *vc = w.rootViewController;
        while (vc) {
            UIView *vcView = vc.viewIfLoaded;
            if (vcView && vcView.superview == nil) {
                // Detached from window — still walkable.
                UIView *m2 = walkSubtree(vcView);
                if (m2) return m2;
            }
            vc = vc.presentedViewController;
        }
    }
    return nil;
}

@implementation EnnioFinder

+ (id)valueForKey:(NSString *)key ofView:(UIView *)view {
    return kvcValueOrNil(view, key);
}


+ (UIView *)findViewByTestID:(NSString *)testID {
    if (testID.length == 0) return nil;
    UIView *cached = cacheLookup(testID);
    if (cached) return cached;

    // Layer 1: O(1) hash lookup in the swizzle-populated testID index.
    // Catches every UIView whose accessibilityIdentifier has been set
    // since the dylib loaded — both Paper and Fabric apps because RN
    // propagates testID via setAccessibilityIdentifier in both archs.
    UIView *indexed = [EnnioTestIDIndex lookup:testID];
    if (indexed) {
        cacheStore(testID, indexed);
        return indexed;
    }

    // Layer 2 + 3: fall back to UIView tree walk. Catches host code
    // that assigns identifiers via runtime/KVC or before the swizzle
    // was installed (rare, but possible during dyld-attach race).
    UIWindow *keyWin = [EnnioBootstrap keyWindow];
    UIView *match = walkByID(keyWin, testID);
    if (!match) {
        // Search every window (modals, alerts, separate scenes).
        match = walkAllWindows(^BOOL(UIView *v) {
            return [v.accessibilityIdentifier isEqualToString:testID];
        });
    }
    if (match) cacheStore(testID, match);
    return match;
}

// Walk UIAccessibility's element tree, not just UIView subviews.
// iOS exposes UIAccessibilityElement proxies for content rendered by
// out-of-process view services (PHPickerViewController, UIDocument-
// PickerViewController, the share sheet) — the proxies live on
// UIRemoteView instances inside our process and carry the remote
// content's accessibilityLabel / accessibilityFrame as if they were
// regular UIKit elements. A subview-only walk misses them; this walk
// matches Maestro / XCUITest in coverage without spawning a runner
// process or invoking an external tool for discovery.
//
// Walks both accessibilityElements (when overridden, e.g. UILabel
// returns the View itself) and accessibilityElementAtIndex: (used by
// UIAccessibilityContainer-conforming proxies). Falls through to
// regular subview traversal for everything else.
static BOOL axMatchesText(id element, NSString *text) {
    if (!element || !text.length) return NO;
    NSString *aLabel = nil;
    NSString *aValue = nil;
    if ([element respondsToSelector:@selector(accessibilityLabel)]) {
        aLabel = [element accessibilityLabel];
    }
    if ([element respondsToSelector:@selector(accessibilityValue)]) {
        aValue = [element accessibilityValue];
    }
    if (strEqualsOrRegex(aLabel, text)) return YES;
    if (strEqualsOrRegex(aValue, text)) return YES;
    if (strEqualsOrRegex(primarySegment(aLabel), text)) return YES;
    if (strEqualsOrRegex(primarySegment(aValue), text)) return YES;
    if (strContainsOrRegex(aLabel, text)) return YES;
    if (strContainsOrRegex(aValue, text)) return YES;
    return NO;
}

static CGRect axFrameOf(id element) {
    if ([element respondsToSelector:@selector(accessibilityFrame)]) {
        return [element accessibilityFrame];
    }
    return CGRectZero;
}

typedef struct { CGRect rect; int rank; CGFloat area; BOOL found; } AxMatch;

// Proxies-only AX find: match only accessibility elements that are not
// UIViews — what the view walk cannot see (remote-view proxies, SwiftUI) —
// plus the cross-process host synth. Used for an instant look ahead of the
// view poll, where a UIView match would bypass the walk's hidden/topmost
// filters (a label on the screen behind a still-mounting push or modal).
static BOOL g_axProxiesOnly = NO;

static void collectAxByText(id root,
                            NSString *text,
                            NSMutableArray *outRects,
                            NSMutableSet *visited,
                            UIView *_Nullable container) {
    if (!root) return;
    // The nearest UIView owning this element: itself, or the view whose
    // accessibility elements we are walking.
    UIView *owner = [root isKindOfClass:UIView.class] ? (UIView *)root : container;
    NSValue *idVal = [NSValue valueWithNonretainedObject:root];
    if ([visited containsObject:idVal]) return;
    [visited addObject:idVal];
    // A view the accessibility tree does not expose hides its whole subtree:
    // hidden, fully transparent, or accessibilityElementsHidden. Without this
    // an app that keeps every page mounted and fades the off-page ones to 0
    // (opacity- and a11y-driven pagers) reads as all pages visible at once.
    // Proxies that are not UIViews (UIRemoteView's elements) carry no such
    // state and are walked as before.
    if ([root isKindOfClass:UIView.class]) {
        UIView *v = (UIView *)root;
        if (v.hidden || v.alpha < 0.01 || v.accessibilityElementsHidden) return;
    }

    // proxiesOnly: a proxy counts only when its owning view is on screen and
    // in the topmost presented controller — the view walk's own filters —
    // so a proxy on a covered or hidden screen can't answer the early look.
    BOOL eligible = !g_axProxiesOnly ||
        (![root isKindOfClass:UIView.class] && owner && viewIsLikelyOnScreen(owner) &&
         finderVCInTopmost(finderHostingVC(owner), finderTopmostPresentedVC()));
    if (eligible && axMatchesText(root, text)) {
        CGRect r = axFrameOf(root);
        if (!CGRectIsEmpty(r)) {
            // Filter off-screen elements. AX walker exposes cached /
            // recycled views (e.g. RN-Navigation's off-screen tab
            // cache) at synthetic coords like x = -300. Tests would
            // false-match these as "visible" — assertNotVisible would
            // fail because the AX element persists invisible to the
            // user. Bound rect to the key window's bounds.
            UIWindow *keyWin = nil;
            for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
                if (![scene isKindOfClass:UIWindowScene.class]) continue;
                for (UIWindow *w in ((UIWindowScene *)scene).windows) {
                    if (w.isKeyWindow) { keyWin = w; break; }
                }
                if (keyWin) break;
            }
            CGRect bounds = keyWin ? keyWin.bounds : CGRectMake(0, 0, 9999, 9999);
            if (!CGRectIsEmpty(CGRectIntersection(r, bounds))) {
                [outRects addObject:[NSValue valueWithCGRect:r]];
            }
        }
    }

    // Walk accessibilityElements (UIView override path + UIRemoteView
    // proxies). When overridden, this REPLACES subviews as the AX
    // children — we still walk both to maximise coverage.
    if ([root respondsToSelector:@selector(accessibilityElements)]) {
        id elems = [root accessibilityElements];
        if ([elems isKindOfClass:NSArray.class]) {
            for (id e in (NSArray *)elems) {
                collectAxByText(e, text, outRects, visited, owner);
            }
        }
    }
    // Walk accessibilityElementAtIndex: — used by
    // UIAccessibilityContainer-conforming objects (most UIRemoteView
    // proxies) that don't expose accessibilityElements directly.
    if ([root respondsToSelector:@selector(accessibilityElementCount)] &&
        [root respondsToSelector:@selector(accessibilityElementAtIndex:)]) {
        NSInteger n = [root accessibilityElementCount];
        // Cap walk depth at 1024 per container — sane bound against
        // pathological proxies that return huge counts.
        if (n > 0 && n < 4096) {
            for (NSInteger i = 0; i < n; i++) {
                id sub = [root accessibilityElementAtIndex:i];
                if (sub) collectAxByText(sub, text, outRects, visited, owner);
            }
        }
    }
    // Subview fallback for plain UIView trees that don't override
    // either of the above (the common case).
    if ([root isKindOfClass:UIView.class]) {
        for (UIView *sub in [(UIView *)root subviews]) {
            collectAxByText(sub, text, outRects, visited, owner);
        }
    }
}

// Find the topmost presented view controller, walking the
// presentation chain across every UIWindow + scene. Used to detect
// known cross-process VCs (PHPicker, share sheet, document picker)
// whose contents we can't introspect but whose presence we can
// confirm — and whose well-known label set we can synthesise rects
// for, since the in-process VC class identifies the chrome layout.
// Returns every VC in every window's presentation chain. Used by
// the cross-process synthesiser to find a recognisable known-host
// VC anywhere in the chain — the "top" alone misses cases where
// iOS layers an internal helper VC above the recognisable picker
// (e.g. ExpoScreenOrientation injects a wrapper above PHPicker).
static NSArray<UIViewController *> *allPresentedViewControllers(void) {
    NSMutableArray<UIViewController *> *all = [NSMutableArray new];
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *w in ((UIWindowScene *)scene).windows) {
            UIViewController *vc = w.rootViewController;
            while (vc) {
                [all addObject:vc];
                vc = vc.presentedViewController;
            }
        }
    }
    return all;
}

// Cross-process VC fallback. PHPickerViewController (and friends) is
// just a UIRemoteView host on our side — its labels live in the
// remote process. But the host UIViewController's class identifies
// it, and its chrome layout is stable across iOS versions. When
// we're told to assertVisible / tap a known label on one of these,
// return a synthesised rect computed from the host VC's view frame.
//
// Returns YES only when the asserted text is a known label of the
// detected VC. Coords are best-effort and only used as a positive
// answer to "is this label visible?" — Maestro-style point taps
// (the YAML's `point: "50%,22%"`) still cover the actual photo grid.
// iOS's "Save password?" prompt (_SFAppPasswordSavingViewController): a
// remote view hosted in the keyboard window, its two buttons ("Not Now" /
// "Save") invisible to every in-process walk. It is a card; the buttons sit
// side by side on its bottom row, ~39pt above its bottom edge, at 27% / 73%
// of its width (measured on iOS 26.5; a layout change moves the buttons and
// the synthesized tap misses — the flow then fails on the next step). The card is the smallest remote view under the controller.
// The label is localized, so the selector's alternatives ("Not Now|Non ora")
// are matched against known translations of either button.
static BOOL synthPasswordSavingRect(UIViewController *vc, NSString *text, EnnioRect *out) {
    static NSArray<NSString *> *decline, *save;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        decline = @[ @"not now", @"non ora", @"nicht jetzt", @"pas maintenant", @"ahora no",
                     @"agora não", @"agora nao", @"今はしない" ];
        save = @[ @"save", @"salva", @"sichern", @"enregistrer", @"guardar", @"salvar", @"保存" ];
    });
    int which = 0; // 1 = decline (left), 2 = save (right)
    for (NSString *alt in [text.lowercaseString componentsSeparatedByString:@"|"]) {
        NSString *t = [alt stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        if ([decline containsObject:t]) { which = 1; break; }
        if ([save containsObject:t]) { which = 2; break; }
    }
    if (!which) return NO;
    // Only a prompt that is fully up. While the controller is being
    // presented (or dismissed) the card is not drawn yet but the keyboard
    // still is: a synthesized tap there lands on a key — seen as stray "@"
    // characters typed into the focused field. Report it not visible; the
    // flow's wait polls again a moment later.
    if (!vc.presentingViewController || vc.isBeingPresented || vc.isBeingDismissed) return NO;
    UIView *root = vc.viewIfLoaded;
    if (!root || !root.window) return NO;
    UIView *card = nil;
    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:root];
    while (stack.count) {
        UIView *v = stack.lastObject;
        [stack removeLastObject];
        if ([NSStringFromClass(v.class) containsString:@"RemoteView"] && !v.hidden &&
            v.bounds.size.width > 0 &&
            (!card || v.bounds.size.width * v.bounds.size.height <
                          card.bounds.size.width * card.bounds.size.height)) {
            card = v;
        }
        [stack addObjectsFromArray:v.subviews];
    }
    CGRect f = [root.window convertRect:(card ?: root).bounds fromView:(card ?: root)];
    if (CGRectIsEmpty(f)) return NO;
    CGFloat cx = f.origin.x + f.size.width * (which == 1 ? 0.27 : 0.73);
    CGFloat cy = CGRectGetMaxY(f) - 39;
    out->x = cx - f.size.width * 0.17;
    out->y = cy - 22;
    out->w = f.size.width * 0.34;
    out->h = 44;
    NSLog(@"[ennio] password-saving synth card=%@ (%@) → %@", NSStringFromCGRect(f),
          card ? NSStringFromClass(card.class) : @"vc.view", which == 1 ? @"decline" : @"save");
    return YES;
}

static BOOL synthAxRectForCrossProcess(NSString *text, EnnioRect *out) {
    NSArray<UIViewController *> *all = allPresentedViewControllers();
    if (all.count == 0) return NO;
    UIViewController *phPicker = nil;
    UIViewController *shareSheet = nil;
    for (UIViewController *vc in all) {
        NSString *cls = NSStringFromClass([vc class]);
        if (!phPicker && ([cls containsString:@"PHPicker"] ||
                           [cls containsString:@"PhotoPicker"] ||
                           [cls containsString:@"PHImagePicker"])) {
            phPicker = vc;
        }
        if (!shareSheet && ([cls containsString:@"UIActivityViewController"] ||
                             [cls containsString:@"SLComposeServiceViewController"])) {
            shareSheet = vc;
        }
    }
    for (UIViewController *pw in all) {
        // Only a positive answer short-circuits: another host (a picker
        // behind the prompt) is still checked below.
        if ([NSStringFromClass([pw class]) containsString:@"PasswordSavingViewController"] &&
            synthPasswordSavingRect(pw, text, out)) {
            return YES;
        }
    }
    UIViewController *vc = phPicker ?: shareSheet;
    if (!vc) return NO;
    UIView *vcView = vc.viewIfLoaded;
    if (!vcView || !vcView.window) return NO;
    CGRect winF = [vcView.window convertRect:vcView.bounds fromView:vcView];
    if (CGRectIsEmpty(winF)) return NO;
    NSString *lc = text.lowercaseString;

    BOOL isPhPicker = (vc == phPicker);
    if (isPhPicker) {
        if ([lc isEqualToString:@"photos"] ||
            [lc isEqualToString:@"collections"] ||
            [lc isEqualToString:@"done"] ||
            [lc isEqualToString:@"cancel"] ||
            [lc isEqualToString:@"add"]) {
            // Header tabs (Photos / Collections) — top quarter.
            // Done / Cancel / Add at top corners.
            CGFloat hY = winF.origin.y + winF.size.height * 0.10;
            CGFloat hH = winF.size.height * 0.06;
            CGFloat cx = winF.origin.x + winF.size.width * 0.5;
            if ([lc isEqualToString:@"done"] || [lc isEqualToString:@"add"]) {
                out->x = winF.origin.x + winF.size.width * 0.85;
                out->y = hY;
                out->w = winF.size.width * 0.12;
                out->h = hH;
            } else if ([lc isEqualToString:@"cancel"]) {
                out->x = winF.origin.x + winF.size.width * 0.03;
                out->y = hY;
                out->w = winF.size.width * 0.10;
                out->h = hH;
            } else {
                // Photos / Collections — segmented header.
                out->x = cx - winF.size.width * 0.10;
                out->y = hY;
                out->w = winF.size.width * 0.20;
                out->h = hH;
            }
            return YES;
        }
    }
    // Share sheet / activity controller — "Done", "Cancel", "Save"
    // tend to be the only addressable labels from outside.
    BOOL isShareSheet = (vc == shareSheet);
    if (isShareSheet) {
        if ([lc isEqualToString:@"done"] || [lc isEqualToString:@"cancel"]) {
            out->x = winF.origin.x + winF.size.width * 0.85;
            out->y = winF.origin.y + winF.size.height * 0.05;
            out->w = winF.size.width * 0.12;
            out->h = 44;
            return YES;
        }
    }
    return NO;
}

+ (EnnioRect)findAxRectByText:(NSString *)text found:(BOOL *)found {
    return [self findAxRectByText:text found:found regex:NO];
}

+ (EnnioRect)findAxRectByText:(NSString *)text
                        found:(BOOL *)found
                        regex:(BOOL)regex
                  proxiesOnly:(BOOL)proxiesOnly {
    g_axProxiesOnly = proxiesOnly;
    EnnioRect r = [self findAxRectByText:text found:found regex:regex];
    g_axProxiesOnly = NO;
    return r;
}

+ (EnnioRect)findAxRectByText:(NSString *)text found:(BOOL *)found regex:(BOOL)regex {
    setTextSelectorMode(text, regex);
    EnnioRect zero = {0, 0, 0, 0};
    if (found) *found = NO;
    if (text.length == 0) return zero;
    NSMutableArray<NSValue *> *rects = [NSMutableArray new];
    NSMutableSet *visited = [NSMutableSet new];
    // Walk every window's root + presented-VC chain. UIAlertController
    // and presented sheets live in their own window; PHPicker's
    // UIRemoteView lives in the presenting view controller.
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *w in ((UIWindowScene *)scene).windows) {
            collectAxByText(w, text, rects, visited, nil);
            UIViewController *vc = w.rootViewController;
            while (vc) {
                UIView *vv = vc.viewIfLoaded;
                if (vv && !vv.superview) {
                    collectAxByText(vv, text, rects, visited, nil);
                }
                vc = vc.presentedViewController;
            }
        }
    }
    if (rects.count == 0) {
        // The early look (proxiesOnly) synthesizes only the Save-password
        // prompt: it covers everything (keyboard window included) and is
        // reported only once fully presented, so nothing in-app can be
        // shadowed by it. Other hosts (a picker anywhere in the chain) could
        // shadow an in-app button still mounting above them — they wait for
        // the full lookup after the poll.
        if (g_axProxiesOnly) {
            for (UIViewController *pw in allPresentedViewControllers()) {
                EnnioRect r = {0, 0, 0, 0};
                if ([NSStringFromClass([pw class]) containsString:@"PasswordSavingViewController"] &&
                    synthPasswordSavingRect(pw, text, &r)) {
                    if (found) *found = YES;
                    return r;
                }
            }
            return zero;
        }
        // Last resort: cross-process VC chrome geometry synth.
        // PHPicker / share sheet / doc picker — known-class hosts
        // whose chrome labels live in a remote process. We can't
        // walk into them, but the host VC class lets us compute
        // approximate rects for their well-known buttons (Done,
        // Photos, Cancel, etc.). Tried AFTER in-process walks fail
        // so we don't shadow a real in-process button (e.g. a
        // cropper VC presented above PHPicker has its own real
        // Done in our process — we should find that first).
        EnnioRect synth = {0, 0, 0, 0};
        if (synthAxRectForCrossProcess(text, &synth)) {
            if (found) *found = YES;
            return synth;
        }
        return zero;
    }
    // Prefer smaller-area rect (the leaf, not a wrapping container).
    CGRect best = [rects.firstObject CGRectValue];
    CGFloat bestArea = best.size.width * best.size.height;
    for (NSValue *v in rects) {
        CGRect r = [v CGRectValue];
        if (CGRectIsEmpty(r)) continue;
        CGFloat a = r.size.width * r.size.height;
        if (a > 0 && a < bestArea) {
            best = r;
            bestArea = a;
        }
    }
    if (CGRectIsEmpty(best)) return zero;
    EnnioRect out = { best.origin.x, best.origin.y, best.size.width, best.size.height };
    if (found) *found = YES;
    return out;
}

+ (UIView *)findViewByText:(NSString *)text {
    return [self findViewByText:text relaxed:NO regex:NO];
}

+ (UIView *)findViewByText:(NSString *)text relaxed:(BOOL)relaxed {
    return [self findViewByText:text relaxed:relaxed regex:NO];
}

+ (void)setTextFindLeaf:(BOOL)leaf {
    g_textFindLeaf = leaf;
}

+ (void)setTextRelation:(NSString *)kind anchor:(CGRect)anchor {
    if ([kind isEqualToString:@"below"]) g_relationKind = EnnioRelationBelow;
    else if ([kind isEqualToString:@"above"]) g_relationKind = EnnioRelationAbove;
    else if ([kind isEqualToString:@"leftOf"]) g_relationKind = EnnioRelationLeftOf;
    else if ([kind isEqualToString:@"rightOf"]) g_relationKind = EnnioRelationRightOf;
    else g_relationKind = EnnioRelationNone;
    g_relationAnchor = anchor;
}

+ (UIView *)findViewByText:(NSString *)text relaxed:(BOOL)relaxed regex:(BOOL)regex {
    // Set the selector mode for the matchers, from the CLI's authoritative flag.
    setTextSelectorMode(text, regex);
    if (text.length == 0) return nil;
    UIWindow *keyWin = [EnnioBootstrap keyWindow];
    UIView *match = walkByTextEx(keyWin, text, relaxed);
    if (!match && g_relationKind == EnnioRelationNone) {
        match = walkAllWindows(^BOOL(UIView *v) {
            if ([v.accessibilityLabel isEqualToString:text]) return YES;
            if ([v.accessibilityValue isEqualToString:text]) return YES;
            if ([v isKindOfClass:UILabel.class] &&
                [((UILabel *)v).text isEqualToString:text])
                return YES;
            if ([v isKindOfClass:UIButton.class]) {
                NSString *title = [((UIButton *)v) titleForState:UIControlStateNormal];
                if ([title isEqualToString:text]) return YES;
            }
            return NO;
        });
    }
    return match;
}

+ (EnnioRect)windowRectFor:(UIView *)view {
    EnnioRect zero = {0, 0, 0, 0};
    if (!view || !view.window) return zero;
    CGRect r = [view.window convertRect:view.bounds fromView:view];
    EnnioRect out = {r.origin.x, r.origin.y, r.size.width, r.size.height};
    return out;
}

+ (BOOL)isBehindTopmostPresentation:(UIView *)view {
    if (!view) return NO;
    UIViewController *host = finderHostingVC(view);
    UIViewController *top = finderTopmostPresentedVC();
    if (!host || !top) return NO; // fail-open: can't tell
    return !finderVCInTopmost(host, top);
}

+ (BOOL)isViewTransitioning:(UIView *)view {
    if (!view) return NO;
    UIViewController *vc = finderHostingVC(view);
    for (; vc; vc = vc.parentViewController) {
        if (vc.isBeingDismissed || vc.isBeingPresented) return YES;
        if (vc.isMovingFromParentViewController || vc.isMovingToParentViewController) return YES;
    }
    return NO;
}

+ (BOOL)isOnScreen:(UIView *)view {
    if (!view) return NO;
    UIWindow *win = view.window;
    if (!win) return NO;
    if (view.hidden) return NO;
    if (view.alpha < 0.01) return NO;
    // Hidden from accessibility = not on screen, as Maestro sees it (see
    // viewIsLikelyOnScreen).
    if (view.accessibilityElementsHidden) return NO;
    // Walk ancestor chain for hidden / alpha=0 / hidden from accessibility.
    for (UIView *p = view.superview; p && p != win; p = p.superview) {
        if (p.hidden || p.alpha < 0.01 || p.accessibilityElementsHidden) return NO;
    }
    CGRect winRect = [win convertRect:view.bounds fromView:view];
    if (winRect.size.width <= 0 || winRect.size.height <= 0) return NO;
    return !CGRectIsEmpty(CGRectIntersection(winRect, win.bounds));
}

+ (void)invalidateCache {
    ensureCache();
    @synchronized(g_cache) {
        [g_cache removeAllObjects];
    }
}

@end
