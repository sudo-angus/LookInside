# iOS 26 `_UIMultiLayer` 截图渲染适配设计

> 2026-04-11 · 分支：`bugfix/layer-transmit`

## 1. 背景

iOS 26 引入了 `_UIMultiLayer`，当 UIView 需要多层渲染（阴影、模糊等效果）时，UIKit 调用 `_backing_wrapLayerInIntermediate` 将 `view.layer` 包裹在一个 `_UIMultiLayer` 中：

```
parent.layer
  └── _UIMultiLayer  (delegate = view, view.layer ≠ _UIMultiLayer)
       ├── view.layer  (transform/opacity 重置为 identity/1.0)
       │   ├── childView1._outermostLayer
       │   └── childView2._outermostLayer
       └── intermediateLayer_A  (效果层)
```

关键 API：
- `[view _outermostLayer]` — 返回 `_UIMultiLayer`（非 MultiLayer 时返回 `view.layer`）
- `view.layer` — 始终返回内层 backing layer

### 1.1 当前问题

LookInside 的 `lks_hostView` 通过 `view.layer == self` 判断宿主视图。`_UIMultiLayer` 不满足此条件，被当作孤立 CALayer 处理。导致：

1. **折叠时截图缺失**：`_UIMultiLayer` 无法走 `drawViewHierarchyInRect:` 路径，`renderInContext:` 对特殊效果层渲染不完整
2. **层级树多出一层**：`_UIMultiLayer` 作为额外的 orphan layer 节点出现在 `view.layer` 之上

### 1.2 Xcode View Debugger 的处理方式（IDA 逆向）

来源：`libViewDebuggerSupport.dylib`（iOS 26.3.1, 23D8133, iPhone14,2）

**检测**：`__dbg_renderingModeIsMultiLayer` → `_outermostLayer != layer`

**层级**：`__dbg_layer` 返回 `_outermostLayer`；`debugHierarchyObjectsInGroupWithID:` 对 `"com.apple.QuartzCore.CALayer"` 分组返回 `[view __dbg_layer]`

**Solo 截图**（`__dbg_snapshotImage`，地址 `0x130ec`）：
1. 遍历所有 subviews，保存各自 layer.opacity，设为 0
2. `[self.layer renderInContext:context]` — 使用内层 layer
3. 恢复 opacity

**Group 截图**（`__dbg_snapshotImageRenderedUsingDrawHierarchyInRect`，地址 `0x13394`）：
1. 沿 superview 链找到 root view（window 或最顶层 superview）
2. 将 self.bounds 转换到 root 坐标系
3. 收集遮挡的 sibling views + 自身 subviews → 保存 alpha，设为 ≈0
4. `[rootView drawViewHierarchyInRect:afterScreenUpdates:YES]`，通过偏移 rect 裁剪到目标区域
5. 恢复 alpha

## 2. 设计决策

| 决策项 | 选择 |
|---|---|
| 层级展示 | 将 `_UIMultiLayer` 折叠进 view 节点，属性面板标注 "MultiLayer" |
| Intermediate layers | 作为 "Effect Layers" 特殊分组显示在 view 子项中 |
| 截图策略 | 对齐 Xcode：group 用 drawViewHierarchyInRect，solo 隐藏 subviews 的 opacity 后对 view.layer renderInContext |
| 实现策略 | 扩展 `lks_hostView` 统一识别 + 关键路径（solo 截图、sublayer 遍历）特化处理 |

## 3. 改动详述

### 3.1 MultiLayer 检测 — `CALayer+LookinServer`

新增两个方法，一个扩展：

```objc
/// Returns YES when this layer is a _UIMultiLayer wrapping a view.
- (BOOL)lks_isMultiLayerContainer;

/// Returns view.layer (the inner backing layer) when this is a _UIMultiLayer, nil otherwise.
- (CALayer *)lks_multiLayerInnerLayer;
```

实现逻辑：
- `lks_isMultiLayerContainer`：`self.delegate` 是 UIView，`[view respondsToSelector:@selector(_outermostLayer)]`，且 `[view _outermostLayer] == self && view.layer != self`
- `lks_multiLayerInnerLayer`：当 `lks_isMultiLayerContainer` 为 YES 时，返回 `[(UIView *)self.delegate layer]`

扩展 `lks_hostView`：

```objc
- (LookinView *)lks_hostView {
    if (self.delegate && [self.delegate isKindOfClass:LookinView.class]) {
        LookinView *view = (LookinView *)self.delegate;
        if (view.layer == self) {
            return view;
        }
        // MultiLayer: _outermostLayer == self
        if ([view respondsToSelector:@selector(_outermostLayer)]
            && [view performSelector:@selector(_outermostLayer)] == self) {
            return view;
        }
    }
    return nil;
}
```

### 3.2 Group 截图 — `lks_groupScreenshotWithLowQuality:`

`lks_hostView` 识别后，现有逻辑自动走 `drawViewHierarchyInRect:` 分支（当 host view 存在且 scene 在前台时）。`_outermostLayer.frame` 包含原始几何信息，坐标计算正确。

唯一调整：当 `lks_isMultiLayerContainer == YES` 时，`drawViewHierarchyInRect:` 的 rect 使用 `_outermostLayer.bounds.size`（而非 `self.frame.size`，因为两者在 MultiLayer 下一致，但显式使用 bounds 更安全）。

当 `drawViewHierarchyInRect:` 不可用（后台 scene）时，回退到 `[self renderInContext:]`——此时 self 是 `_outermostLayer`，能渲染完整的多层栈。

### 3.3 Solo 截图 — `lks_soloScreenshotWithLowQuality:`

当 `lks_isMultiLayerContainer == YES` 时，使用 Xcode 的方式：

```
1. innerLayer = self.lks_multiLayerInnerLayer
2. hostView = self.lks_hostView
3. 遍历 hostView.subviews，保存各 subview.layer.opacity，设为 0
4. 创建 graphics context (size = self.frame.size, scale = renderScale)
5. [innerLayer renderInContext:context]
6. 获取 image
7. 恢复所有 subview.layer.opacity
```

当 `lks_isMultiLayerContainer == NO` 时，维持现有逻辑（隐藏 sublayers.hidden，renderInContext self）。

### 3.4 层级构建 — `LKS_HierarchyDisplayItemsMaker`

#### 3.4.1 `_displayItemWithLayer:` 中的 MultiLayer 处理（iOS）

当 layer 通过 `lks_isMultiLayerContainer` 检测为 MultiLayer 时：

**Item 属性**：
- `frame` / `bounds`：使用 `_outermostLayer`（self）的值——它保留了原始几何
- `layerObject`：注册 `_outermostLayer`
- `viewObject`：注册 host view
- `hostViewControllerObject`：照常查找
- `isHidden` / `alpha`：使用 `_outermostLayer` 的值

**Sublayer 遍历**：
```
innerLayer = self.lks_multiLayerInnerLayer
allSublayers = _outermostLayer.sublayers

normalChildren = innerLayer.sublayers  → 递归 _displayItemWithLayer:
effectLayers = allSublayers.filter { $0 != innerLayer }  → 收集为 "Effect Layers" 分组
```

#### 3.4.2 跳过内层 layer 的独立节点

当遍历到一个 layer 且其 superlayer 是一个已识别的 `_UIMultiLayer` 时，该 layer 不应再创建为独立节点——它已被折叠进 view 节点。

实现方式：在 `_displayItemWithLayer:` 入口检测 `layer.superlayer.lks_isMultiLayerContainer && layer == [(UIView *)layer.superlayer.delegate layer]`，若匹配则返回 nil（由 MultiLayer 的处理路径统一创建）。

但考虑到 `_displayItemWithLayer:` 是被 MultiLayer 处理路径主动调用来遍历 `innerLayer.sublayers` 的（不会传入 innerLayer 本身），这个检测实际上不会被触发。保险起见仍加上此守卫。

#### 3.4.3 Effect Layers 分组

创建一个特殊的 `LookinDisplayItem`：
- `customDisplayTitle` = `@"Effect Layers"`
- `subitems` = 对每个 intermediate layer 递归调用 `_displayItemWithLayer:`
- 插入到 view 节点的 subitems 末尾（在正常子项之后）
- 仅当 intermediate layers 非空时创建

### 3.5 属性标注

在 `LKS_CustomAttrGroupsMaker` 中，当检测到 MultiLayer 时，向 view 的属性列表添加：

- 组：Rendering
- 属性名：MultiLayer
- 类型：BOOL
- 值：YES
- 只读

### 3.6 运行时安全

- 所有 `_outermostLayer` 调用通过 `respondsToSelector:` 守护
- `_UIMultiLayer` 类名不做硬编码检测（依赖行为检测：`_outermostLayer != layer`）
- iOS < 26 不存在 `_outermostLayer` 方法 → `respondsToSelector:` 返回 NO → 所有新路径不触发

## 4. 改动文件清单

| 文件 | 改动 |
|---|---|
| `Sources/LookinServer/Server/Category/CALayer+LookinServer.h` | 新增 `lks_isMultiLayerContainer`、`lks_multiLayerInnerLayer` 声明 |
| `Sources/LookinServer/Server/Category/CALayer+LookinServer.m` | 实现上述方法；扩展 `lks_hostView`；修改 `lks_soloScreenshotWithLowQuality:` |
| `Sources/LookinServer/Server/Others/LKS_HierarchyDisplayItemsMaker.m` | `_displayItemWithLayer:` 添加 MultiLayer 分支；Effect Layers 分组 |
| `Sources/LookinServer/Server/Others/LKS_CustomAttrGroupsMaker.m` | 添加 MultiLayer BOOL 属性标注 |

## 5. 不做的事

- 不修改 macOS 代码路径（macOS 不存在 `_UIMultiLayer`）
- 不为 `_UIMultiLayer` 创建新的 LookinDisplayItem 子类
- 不修改客户端（LookInside macOS app）代码
- 不修改 `LookinDisplayItem` 数据模型（通过现有字段 `customDisplayTitle` 和 `subitems` 实现 Effect Layers 分组）

## 6. 验证清单

- [ ] iOS 26 Simulator 编译通过（swift build / xcodebuild）
- [ ] iOS < 26 Simulator 编译通过且行为不变
- [ ] macOS target 编译通过
- [ ] MultiLayer view 在 Lookin 层级树中显示为单个 view 节点（无额外 _UIMultiLayer orphan 层）
- [ ] 折叠状态下 group 截图完整显示所有效果层内容
- [ ] 展开后 Effect Layers 分组正确显示 intermediate layers
- [ ] 非 MultiLayer view 的渲染行为不受影响
- [ ] 属性面板显示 "MultiLayer: YES" 标注
