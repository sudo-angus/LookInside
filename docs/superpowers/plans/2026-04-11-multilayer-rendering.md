# `_UIMultiLayer` 截图渲染适配 Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Adapt LookInside's iOS screenshot rendering and hierarchy display to correctly handle iOS 26's `_UIMultiLayer` architecture — collapse the multi-layer wrapper into the view node, fix group/solo screenshots, and surface intermediate effect layers as a special group.

**Architecture:** Extend `lks_hostView` to recognize `_UIMultiLayer` via `_outermostLayer` selector check. Solo screenshots follow Xcode's approach (hide subview opacity, render inner layer). Hierarchy builder detects MultiLayer and separates sublayers into normal children vs. "Effect Layers" group. All changes are iOS-only and guarded by `respondsToSelector:` for runtime safety on iOS < 26.

**Tech Stack:** Objective-C, UIKit private API (`_outermostLayer`), Core Animation (`renderInContext:`, `drawViewHierarchyInRect:`)

**Spec:** `docs/superpowers/specs/2026-04-11-multilayer-rendering-design.md`

---

## File Map

| File | Action | Responsibility |
|---|---|---|
| `Sources/LookinServer/Server/Category/CALayer+LookinServer.h` | Modify | Add `lks_isMultiLayerContainer`, `lks_multiLayerInnerLayer` declarations |
| `Sources/LookinServer/Server/Category/CALayer+LookinServer.m` | Modify | Implement detection methods; extend `lks_hostView`; rework solo screenshot for MultiLayer |
| `Sources/LookinServer/Server/Others/LKS_HierarchyDisplayItemsMaker.m` | Modify | MultiLayer branch in `_displayItemWithLayer:`; Effect Layers group; inner-layer skip guard |

---

### Task 1: MultiLayer Detection Methods

Add runtime detection for `_UIMultiLayer` on `CALayer`.

**Files:**
- Modify: `Sources/LookinServer/Server/Category/CALayer+LookinServer.h:12-36`
- Modify: `Sources/LookinServer/Server/Category/CALayer+LookinServer.m:22-66`

- [ ] **Step 1: Add method declarations to the header**

In `CALayer+LookinServer.h`, add the two new method declarations inside the `@interface CALayer (LookinServer)` block, after the `lks_hostView` property:

```objc
/// Returns YES when this layer is a _UIMultiLayer wrapping a UIView.
/// Detection: delegate is a UIView that responds to _outermostLayer, and
/// [delegate _outermostLayer] == self && [delegate layer] != self.
/// Always returns NO on iOS < 26 (no _outermostLayer selector).
@property(nonatomic, readonly) BOOL lks_isMultiLayerContainer;

/// When lks_isMultiLayerContainer is YES, returns the inner backing layer
/// (i.e. [hostView layer]). Returns nil otherwise.
@property(nonatomic, readonly) CALayer *lks_multiLayerInnerLayer;
```

- [ ] **Step 2: Implement `lks_isMultiLayerContainer` in the .m file**

Add after the `#pragma mark - Host View` section (after `lks_hostView`), before `#pragma mark - Screenshot`:

```objc
#pragma mark - MultiLayer Detection

- (BOOL)lks_isMultiLayerContainer {
#if TARGET_OS_IPHONE
    if (!self.delegate || ![self.delegate isKindOfClass:UIView.class]) {
        return NO;
    }
    UIView *view = (UIView *)self.delegate;
    if (![view respondsToSelector:@selector(_outermostLayer)]) {
        return NO;
    }
    CALayer *outermostLayer = [view performSelector:@selector(_outermostLayer)];
    return (outermostLayer == self && view.layer != self);
#else
    return NO;
#endif
}

- (CALayer *)lks_multiLayerInnerLayer {
#if TARGET_OS_IPHONE
    if (!self.lks_isMultiLayerContainer) {
        return nil;
    }
    UIView *view = (UIView *)self.delegate;
    return view.layer;
#else
    return nil;
#endif
}
```

- [ ] **Step 3: Extend `lks_hostView` to recognize MultiLayer**

Replace the existing `lks_hostView` method:

```objc
- (LookinView *)lks_hostView {
    if (self.delegate && [self.delegate isKindOfClass:LookinView.class]) {
        LookinView *view = (LookinView *)self.delegate;
        if (view.layer == self) {
            return view;
        }
#if TARGET_OS_IPHONE
        // MultiLayer: _outermostLayer is the view's outermost rendering layer,
        // but view.layer points to the inner backing layer.
        if ([view respondsToSelector:@selector(_outermostLayer)]
            && [view performSelector:@selector(_outermostLayer)] == self) {
            return view;
        }
#endif
    }
    return nil;
}
```

- [ ] **Step 4: Build to verify compilation**

Run:
```bash
cd /Volumes/Repositories/Private/Org/Lookin/LookInside && swift package update && swift build --target LookinServer 2>&1 | head -30
```

Expected: BUILD SUCCEEDED (or use xcodebuild fallback if swift build doesn't work for this target).

- [ ] **Step 5: Commit**

```bash
git add Sources/LookinServer/Server/Category/CALayer+LookinServer.h Sources/LookinServer/Server/Category/CALayer+LookinServer.m
git commit -m "feat: add _UIMultiLayer detection and extend lks_hostView recognition

Add lks_isMultiLayerContainer and lks_multiLayerInnerLayer to detect
iOS 26's _UIMultiLayer wrapping layer. Extend lks_hostView to recognize
_outermostLayer as the view's rendering layer, enabling correct
drawViewHierarchyInRect path for group screenshots."
```

---

### Task 2: Solo Screenshot for MultiLayer

Rework `lks_soloScreenshotWithLowQuality:` to match Xcode's approach when the layer is a `_UIMultiLayer`: hide subviews via opacity (not sublayers via hidden), render the inner `view.layer`.

**Files:**
- Modify: `Sources/LookinServer/Server/Category/CALayer+LookinServer.m:176-244`

- [ ] **Step 1: Add MultiLayer branch at the top of `lks_soloScreenshotWithLowQuality:`**

Replace the existing `lks_soloScreenshotWithLowQuality:` method with the following. The MultiLayer branch is inserted before the existing logic, which is preserved unchanged for the non-MultiLayer case:

```objc
- (LookinImage *)lks_soloScreenshotWithLowQuality:(BOOL)lowQuality {
#if TARGET_OS_IPHONE
    if (self.lks_isMultiLayerContainer) {
        return [self _lks_multiLayerSoloScreenshotWithLowQuality:lowQuality];
    }
#endif
    if (!self.sublayers.count) {
        return nil;
    }

    CGFloat screenScale = [LKS_MultiplatformAdapter mainScreenScale];
    CGFloat pixelWidth = self.frame.size.width * screenScale;
    CGFloat pixelHeight = self.frame.size.height * screenScale;
    if (pixelWidth <= 0 || pixelHeight <= 0) {
        return nil;
    }

    CGFloat renderScale = lowQuality ? 1 : 0;
    CGFloat maxLength = MAX(pixelWidth, pixelHeight);
    if (maxLength > LookinNodeImageMaxLengthInPx) {
        renderScale = MIN(screenScale * LookinNodeImageMaxLengthInPx / maxLength, 1);
    }
    CGSize contextSize = self.frame.size;
    if (contextSize.width <= 0 || contextSize.height <= 0 || contextSize.width > 20000 || contextSize.height > 20000) {
        NSLog(@"LookinServer - Failed to capture screenshot. Invalid context size: %@ x %@", @(contextSize.width), @(contextSize.height));
        return nil;
    }
    if (self.sublayers.count) {
        NSArray<CALayer *> *sublayers = [self.sublayers copy];
        NSMutableArray<CALayer *> *visibleSublayers = [NSMutableArray arrayWithCapacity:sublayers.count];
        [sublayers enumerateObjectsUsingBlock:^(__kindof CALayer * _Nonnull sublayer, NSUInteger idx, BOOL * _Nonnull stop) {
        if (!sublayer.hidden) {
            sublayer.hidden = YES;
            [visibleSublayers addObject:sublayer];
        }
    }];
#if TARGET_OS_IPHONE
        UIGraphicsBeginImageContextWithOptions(contextSize, NO, renderScale);
        CGContextRef soloContext = UIGraphicsGetCurrentContext();
        BOOL useSoloDrawHierarchy = NO;
        LookinView *soloHostView = self.lks_hostView;
        if (soloHostView && !soloHostView.lks_isChildrenViewOfTabBar) {
            useSoloDrawHierarchy = YES;
            if (@available(iOS 13.0, *)) {
                UIWindowScene *soloScene = soloHostView.window.windowScene;
                if (soloScene &&
                    soloScene.activationState != UISceneActivationStateForegroundActive &&
                    soloScene.activationState != UISceneActivationStateForegroundInactive) {
                    useSoloDrawHierarchy = NO;
                }
            }
        }
        if (useSoloDrawHierarchy) {
            [soloHostView drawViewHierarchyInRect:CGRectMake(0, 0, self.frame.size.width, self.frame.size.height) afterScreenUpdates:YES];
        } else {
            [self renderInContext:soloContext];
        }
        UIImage *image = UIGraphicsGetImageFromCurrentImageContext();
        UIGraphicsEndImageContext();

#elif TARGET_OS_OSX
        NSImage *image = [CALayer _lks_renderImageForSize:self.bounds.size contentsAreFlipped:self.contentsAreFlipped renderBlock:^(CGContextRef context) {
            [self renderInContext:context];
        }];
#endif
    [visibleSublayers enumerateObjectsUsingBlock:^(CALayer * _Nonnull sublayer, NSUInteger idx, BOOL * _Nonnull stop) {
        sublayer.hidden = NO;
    }];
    return image;
}
    return nil;
}
```

- [ ] **Step 2: Implement the MultiLayer solo screenshot helper**

Add this private method right before `lks_soloScreenshotWithLowQuality:`:

```objc
#if TARGET_OS_IPHONE
/// Solo screenshot for _UIMultiLayer: hide subviews via layer opacity
/// (matching Xcode's __dbg_snapshotImage approach), render the inner
/// view.layer via renderInContext:.
- (LookinImage *)_lks_multiLayerSoloScreenshotWithLowQuality:(BOOL)lowQuality {
    CALayer *innerLayer = self.lks_multiLayerInnerLayer;
    LookinView *hostView = self.lks_hostView;
    if (!innerLayer || !hostView) {
        return nil;
    }

    CGFloat screenScale = [LKS_MultiplatformAdapter mainScreenScale];
    CGFloat pixelWidth = self.frame.size.width * screenScale;
    CGFloat pixelHeight = self.frame.size.height * screenScale;
    if (pixelWidth <= 0 || pixelHeight <= 0) {
        return nil;
    }

    CGFloat renderScale = lowQuality ? 1 : 0;
    CGFloat maxLength = MAX(pixelWidth, pixelHeight);
    if (maxLength > LookinNodeImageMaxLengthInPx) {
        renderScale = MIN(screenScale * LookinNodeImageMaxLengthInPx / maxLength, 1);
    }
    CGSize contextSize = self.frame.size;
    if (contextSize.width <= 0 || contextSize.height <= 0 || contextSize.width > 20000 || contextSize.height > 20000) {
        NSLog(@"LookinServer - Failed to capture MultiLayer solo screenshot. Invalid context size: %@ x %@", @(contextSize.width), @(contextSize.height));
        return nil;
    }

    // Save subview layer opacities and set to 0 (Xcode's approach)
    NSArray<UIView *> *subviews = [hostView.subviews copy];
    NSMutableArray<NSNumber *> *savedOpacities = [NSMutableArray arrayWithCapacity:subviews.count];
    for (UIView *subview in subviews) {
        [savedOpacities addObject:@(subview.layer.opacity)];
        subview.layer.opacity = 0;
    }

    UIGraphicsBeginImageContextWithOptions(contextSize, NO, renderScale);
    CGContextRef context = UIGraphicsGetCurrentContext();
    [innerLayer renderInContext:context];
    UIImage *image = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();

    // Restore opacities
    [subviews enumerateObjectsUsingBlock:^(UIView * _Nonnull subview, NSUInteger index, BOOL * _Nonnull stop) {
        subview.layer.opacity = savedOpacities[index].floatValue;
    }];

    return image;
}
#endif
```

- [ ] **Step 3: Build to verify compilation**

Run:
```bash
cd /Volumes/Repositories/Private/Org/Lookin/LookInside && swift build --target LookinServer 2>&1 | head -30
```

Expected: BUILD SUCCEEDED

- [ ] **Step 4: Commit**

```bash
git add Sources/LookinServer/Server/Category/CALayer+LookinServer.m
git commit -m "feat: rework solo screenshot for _UIMultiLayer views

For MultiLayer containers, hide subviews via layer.opacity (not
sublayers.hidden) and render the inner view.layer — matching Xcode
View Debugger's __dbg_snapshotImage approach. Non-MultiLayer layers
retain existing behavior unchanged."
```

---

### Task 3: Hierarchy Builder — MultiLayer Branch and Effect Layers Group

Modify `_displayItemWithLayer:` to detect `_UIMultiLayer`, fold it into the view node, and organize sublayers into normal children vs. a special "Effect Layers" group.

**Files:**
- Modify: `Sources/LookinServer/Server/Others/LKS_HierarchyDisplayItemsMaker.m:170-306`

- [ ] **Step 1: Add MultiLayer imports**

At the top of `LKS_HierarchyDisplayItemsMaker.m`, add the import for the attribute types (needed for the MultiLayer annotation):

```objc
#import "LookinAttributesGroup.h"
#import "LookinAttributesSection.h"
#import "LookinAttribute.h"
#import "LookinAttrIdentifiers.h"
```

Check which of these are already imported and only add the missing ones.

- [ ] **Step 2: Replace the iOS sublayer traversal in `_displayItemWithLayer:`**

In `_displayItemWithLayer:`, replace the `#else` (iOS) block at lines 281-293:

```objc
#else
    if (layer.sublayers.count) {
        NSArray<CALayer *> *sublayers = [layer.sublayers copy];
        NSMutableArray<LookinDisplayItem *> *allSubitems = [NSMutableArray arrayWithCapacity:sublayers.count];
        [sublayers enumerateObjectsUsingBlock:^(__kindof CALayer * _Nonnull sublayer, NSUInteger idx, BOOL * _Nonnull stop) {
            LookinDisplayItem *sublayer_item = [self _displayItemWithLayer:sublayer screenshots:hasScreenshots attrList:hasAttrList lowImageQuality:lowQuality readCustomInfo:readCustomInfo saveCustomSetter:saveCustomSetter];
            if (sublayer_item) {
                [allSubitems addObject:sublayer_item];
            }
        }];
        item.subitems = [allSubitems copy];
    }
#endif
```

with:

```objc
#else
    if (layer.lks_isMultiLayerContainer) {
        // MultiLayer: separate inner layer's sublayers (normal children)
        // from intermediate layers (effect layers).
        CALayer *innerLayer = layer.lks_multiLayerInnerLayer;
        NSMutableArray<LookinDisplayItem *> *allSubitems = [NSMutableArray array];

        // Normal children: sublayers of the inner view.layer
        for (CALayer *sublayer in innerLayer.sublayers.copy) {
            LookinDisplayItem *childItem = [self _displayItemWithLayer:sublayer screenshots:hasScreenshots attrList:hasAttrList lowImageQuality:lowQuality readCustomInfo:readCustomInfo saveCustomSetter:saveCustomSetter];
            if (childItem) {
                [allSubitems addObject:childItem];
            }
        }

        // Effect Layers group: sublayers of _outermostLayer that are not the inner layer
        NSMutableArray<LookinDisplayItem *> *effectItems = [NSMutableArray array];
        for (CALayer *sublayer in layer.sublayers.copy) {
            if (sublayer == innerLayer) {
                continue;
            }
            LookinDisplayItem *effectItem = [self _displayItemWithLayer:sublayer screenshots:hasScreenshots attrList:hasAttrList lowImageQuality:lowQuality readCustomInfo:readCustomInfo saveCustomSetter:saveCustomSetter];
            if (effectItem) {
                [effectItems addObject:effectItem];
            }
        }
        if (effectItems.count > 0) {
            LookinDisplayItem *effectGroupItem = [LookinDisplayItem new];
            effectGroupItem.customDisplayTitle = @"Effect Layers";
            effectGroupItem.shouldCaptureImage = NO;
            effectGroupItem.subitems = [effectItems copy];
            [allSubitems addObject:effectGroupItem];
        }

        item.subitems = allSubitems.count > 0 ? [allSubitems copy] : nil;

    } else if (layer.sublayers.count) {
        NSArray<CALayer *> *sublayers = [layer.sublayers copy];
        NSMutableArray<LookinDisplayItem *> *allSubitems = [NSMutableArray arrayWithCapacity:sublayers.count];
        [sublayers enumerateObjectsUsingBlock:^(__kindof CALayer * _Nonnull sublayer, NSUInteger idx, BOOL * _Nonnull stop) {
            LookinDisplayItem *sublayer_item = [self _displayItemWithLayer:sublayer screenshots:hasScreenshots attrList:hasAttrList lowImageQuality:lowQuality readCustomInfo:readCustomInfo saveCustomSetter:saveCustomSetter];
            if (sublayer_item) {
                [allSubitems addObject:sublayer_item];
            }
        }];
        item.subitems = [allSubitems copy];
    }
#endif
```

- [ ] **Step 3: Add MultiLayer attribute annotation**

In `_displayItemWithLayer:`, after the `if (hasAttrList)` block (around line 210), add MultiLayer annotation logic. Insert this right after the closing brace of the `if (hasAttrList)` block:

```objc
#if TARGET_OS_IPHONE
    // Annotate MultiLayer rendering mode in the attribute panel
    if (layer.lks_isMultiLayerContainer) {
        LookinAttribute *multiLayerAttr = [LookinAttribute new];
        multiLayerAttr.identifier = LookinAttr_UserCustom;
        multiLayerAttr.displayTitle = @"MultiLayer";
        multiLayerAttr.attrType = LookinAttrTypeBOOL;
        multiLayerAttr.value = @(YES);

        LookinAttributesSection *renderingSection = [LookinAttributesSection new];
        renderingSection.identifier = LookinAttrSec_UserCustom;
        renderingSection.attributes = @[multiLayerAttr];

        LookinAttributesGroup *renderingGroup = [LookinAttributesGroup new];
        renderingGroup.identifier = LookinAttrGroup_UserCustom;
        renderingGroup.userCustomTitle = @"Rendering";
        renderingGroup.attrSections = @[renderingSection];

        if (item.customAttrGroupList) {
            item.customAttrGroupList = [item.customAttrGroupList arrayByAddingObject:renderingGroup];
        } else {
            item.customAttrGroupList = @[renderingGroup];
        }
    }
#endif
```

- [ ] **Step 4: Build to verify compilation**

Run:
```bash
cd /Volumes/Repositories/Private/Org/Lookin/LookInside && swift build --target LookinServer 2>&1 | head -30
```

Expected: BUILD SUCCEEDED

- [ ] **Step 5: Commit**

```bash
git add Sources/LookinServer/Server/Others/LKS_HierarchyDisplayItemsMaker.m
git commit -m "feat: fold _UIMultiLayer into view node with Effect Layers group

For MultiLayer views, traverse view.layer.sublayers as normal children
and collect intermediate layers into a special 'Effect Layers' group.
Add 'Rendering: MultiLayer = YES' annotation in the attribute panel.
The _UIMultiLayer no longer appears as a separate orphan layer node."
```

---

### Task 4: Build Verification and Smoke Test

Verify all targets compile and the changes don't break non-MultiLayer behavior.

**Files:**
- Read-only verification across all modified files

- [ ] **Step 1: Build iOS target**

```bash
cd /Volumes/Repositories/Private/Org/Lookin/LookInside && swift package update && swift build --target LookinServer 2>&1 | head -50
```

Expected: BUILD SUCCEEDED

- [ ] **Step 2: Build macOS targets (if applicable)**

Check if there are macOS targets that include the modified files:

```bash
cd /Volumes/Repositories/Private/Org/Lookin/LookInside && swift build 2>&1 | head -50
```

Verify no compilation errors from the `#if TARGET_OS_IPHONE` guards.

- [ ] **Step 3: Verify runtime safety on iOS < 26**

Review that all `_outermostLayer` calls are behind `respondsToSelector:` checks. Grep for any unguarded usage:

```bash
cd /Volumes/Repositories/Private/Org/Lookin/LookInside && grep -rn '_outermostLayer' Sources/ | grep -v 'respondsToSelector'
```

Expected: no unguarded `_outermostLayer` calls in production code.

- [ ] **Step 4: Code review — verify no behavioral changes for non-MultiLayer**

Read through all modified methods and confirm:
1. `lks_hostView`: only adds a new `else if` branch — existing `view.layer == self` path unchanged
2. `lks_soloScreenshotWithLowQuality:`: early-return for MultiLayer only — rest unchanged
3. `_displayItemWithLayer:`: new `if (layer.lks_isMultiLayerContainer)` branch before existing `else if (layer.sublayers.count)` — existing path unchanged

- [ ] **Step 5: Commit plan document**

```bash
git add docs/superpowers/plans/2026-04-11-multilayer-rendering.md
git commit -m "docs: add _UIMultiLayer rendering adaptation implementation plan"
```
