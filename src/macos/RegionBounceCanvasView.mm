#import "RegionBounceCanvasView.h"

#include "RegionSimulation.hpp"

#include <algorithm>
#include <cmath>
#include <memory>
#include <vector>

using region_bounce::Agent;
using region_bounce::Cell;
using region_bounce::Color;
using region_bounce::Configuration;
using region_bounce::Simulation;

namespace {

constexpr CGFloat kGlowBlur = 1.4;

struct ReleaseImage {
  void operator()(CGImageRef image) const { CGImageRelease(image); }
};

struct GridGeometry {
  GridGeometry(NSRect bounds, const Simulation &simulation)
      : cellSize(NSWidth(bounds) / simulation.columns()),
        originX(NSMinX(bounds)),
        originY(NSMidY(bounds) - cellSize * simulation.rows() / 2.0),
        ballRadius(std::max<CGFloat>(2.0, cellSize * 0.28)) {}

  NSRect cellRect(int column, int row) const {
    return NSMakeRect(originX + column * cellSize, originY + row * cellSize, cellSize + 0.5,
                      cellSize + 0.5);
  }

  NSRect ballRect(const Agent &agent, CGFloat radius) const {
    return NSMakeRect(originX + agent.x * cellSize - radius,
                      originY + agent.y * cellSize - radius, radius * 2.0, radius * 2.0);
  }

  CGFloat cellSize;
  CGFloat originX;
  CGFloat originY;
  CGFloat ballRadius;
};

void SetBallGlow(CGContextRef context, CGFloat radius, CGSize offset) {
  CGContextSetShadowWithColor(context, offset, radius * kGlowBlur,
                              [NSColor colorWithWhite:1.0 alpha:0.45].CGColor);
}

} // namespace

@implementation RegionBounceCanvasView {
  std::unique_ptr<Simulation> _simulation;
  RegionBounceSettings *_settings;
  BOOL _active;
  NSTimeInterval _lastTick;
  NSTimeInterval _worldAge;
  NSInteger _currentRows;
  std::vector<Cell> _previousCells;
  std::unique_ptr<CGImage, ReleaseImage> _ballGlow;
  CGFloat _ballGlowRadius;
  CGFloat _ballGlowScale;
}

- (instancetype)initWithFrame:(NSRect)frame {
  return [self initWithFrame:frame settings:[[RegionBounceSettings alloc] init]];
}

- (nullable instancetype)initWithCoder:(NSCoder *)coder {
  self = [super initWithCoder:coder];
  if (self) {
    [self applySettings:[[RegionBounceSettings alloc] init]];
  }
  return self;
}

- (instancetype)initWithFrame:(NSRect)frame settings:(RegionBounceSettings *)settings {
  self = [super initWithFrame:frame];
  if (self) {
    self.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    [self applySettings:settings];
  }
  return self;
}

- (BOOL)isOpaque {
  return YES;
}

- (BOOL)isFlipped {
  return YES;
}

- (void)setFrameSize:(NSSize)size {
  const BOOL changed = !NSEqualSizes(size, self.frame.size);
  [super setFrameSize:size];
  if (changed && _simulation) {
    [self ensureGridMatchesBounds];
    self.needsDisplay = YES;
  }
}

- (void)viewDidChangeBackingProperties {
  [super viewDidChangeBackingProperties];
  _ballGlow.reset();
  self.needsDisplay = YES;
}

- (void)applySettings:(RegionBounceSettings *)settings {
  RegionBounceSettings *next = [settings copy];
  [next normalize];
  const BOOL rebuild = !_settings || _settings.mapColors != next.mapColors ||
                       _settings.gridColumns != next.gridColumns ||
                       _settings.speed != next.speed || _settings.palette != next.palette;
  _settings = next;
  if (rebuild) {
    [self rebuildForCurrentBounds];
  }
  self.needsDisplay = YES;
}

- (void)rebuildForCurrentBounds {
  const NSSize size = self.bounds.size;
  const double width = std::max(1.0, static_cast<double>(size.width));
  const double height = std::max(1.0, static_cast<double>(size.height));
  const double cellSize = width / _settings.gridColumns;
  _currentRows = std::max<NSInteger>(2, std::ceil(height / cellSize));

  Configuration configuration;
  configuration.columns = static_cast<int>(_settings.gridColumns);
  configuration.rows = static_cast<int>(_currentRows);
  configuration.mapColorCount = static_cast<int>(_settings.mapColors);
  configuration.speed = _settings.speed;
  configuration.palette = static_cast<int>(_settings.palette);
  _simulation = std::make_unique<Simulation>(configuration);
  _worldAge = 0.0;
  self.needsDisplay = YES;
}

- (void)ensureGridMatchesBounds {
  const NSSize size = self.bounds.size;
  if (size.width <= 0.0 || size.height <= 0.0) {
    return;
  }
  const CGFloat cellSize = size.width / _settings.gridColumns;
  const NSInteger desiredRows = std::max<NSInteger>(2, std::ceil(size.height / cellSize));
  if (!_simulation || desiredRows != _currentRows) {
    [self rebuildForCurrentBounds];
  }
}

- (void)startAnimating {
  _active = YES;
  _lastTick = NSProcessInfo.processInfo.systemUptime;
  [self ensureGridMatchesBounds];
}

- (void)stopAnimating {
  _active = NO;
  _lastTick = 0.0;
  _simulation.reset();
  _ballGlow.reset();
}

- (CGFloat)ballPaintRadiusWithGeometry:(const GridGeometry &)grid {
  if (_settings.darkAppearance) {
    return grid.ballRadius;
  }
  if (_ballGlow && _ballGlowRadius == grid.ballRadius) {
    return CGImageGetWidth(_ballGlow.get()) / (2.0 * _ballGlowScale);
  }
  return grid.ballRadius * (1.0 + 2.0 * kGlowBlur);
}

- (void)invalidateBallsWithGeometry:(const GridGeometry &)grid {
  // Include the antialiased edge and the rounding used to place the glow on backing pixels.
  const CGFloat paintRadius = [self ballPaintRadiusWithGeometry:grid] + 1.0;
  for (const Agent &agent : _simulation->agents()) {
    [self setNeedsDisplayInRect:grid.ballRect(agent, paintRadius)];
  }
}

- (void)tick {
  if (!_active) {
    return;
  }

  [self ensureGridMatchesBounds];
  const NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
  const NSTimeInterval elapsed = std::clamp(now - _lastTick, 0.0, 0.1);
  _lastTick = now;
  _worldAge += elapsed;
  if (_worldAge >= _settings.reseedSeconds) {
    [self reseed];
    return;
  }
  if (!_simulation || NSIsEmptyRect(self.bounds)) {
    return;
  }

  const GridGeometry grid(self.bounds, *_simulation);
  if (_settings.showAgents) {
    [self invalidateBallsWithGeometry:grid];
  }
  const auto conversions = _simulation->statistics().conversions;
  _previousCells = _simulation->cells();
  _simulation->advance(elapsed);
  if (_settings.showAgents) {
    [self invalidateBallsWithGeometry:grid];
  }
  if (conversions == _simulation->statistics().conversions) {
    return;
  }

  const auto &cells = _simulation->cells();
  const int columns = _simulation->columns();
  for (size_t index = 0; index < cells.size(); ++index) {
    if (cells[index].owner != _previousCells[index].owner) {
      const NSRect cellRect = grid.cellRect(static_cast<int>(index % columns),
                                           static_cast<int>(index / columns));
      [self setNeedsDisplayInRect:NSInsetRect(cellRect, -1.0, -1.0)];
    }
  }
}

- (void)reseed {
  if (!_simulation) {
    [self rebuildForCurrentBounds];
  } else {
    _simulation->reset();
    _worldAge = 0.0;
    self.needsDisplay = YES;
  }
}

- (CGImageRef)ballGlowForContext:(CGContextRef)context geometry:(const GridGeometry &)grid {
  const CGAffineTransform transform = CGContextGetUserSpaceToDeviceSpaceTransform(context);
  const CGFloat scale = std::hypot(transform.a, transform.b);
  if (_ballGlow && _ballGlowRadius == grid.ballRadius && _ballGlowScale == scale) {
    return _ballGlow.get();
  }
  _ballGlow.reset();

  // All three balls share one glow raster, which is rebuilt when their size or scale changes.
  const CGFloat radius = grid.ballRadius;
  const CGFloat paintRadiusInPixels = radius * (scale + kGlowBlur) + 2.0;
  const size_t pixels = 2 * static_cast<size_t>(std::ceil(paintRadiusInPixels));
  CGContextRef bitmap = CGBitmapContextCreate(
      nullptr, pixels, pixels, 8, 0, NSColorSpace.sRGBColorSpace.CGColorSpace,
      kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Host);
  if (!bitmap) {
    return nullptr;
  }
  const CGFloat diameter = static_cast<CGFloat>(pixels);
  const CGFloat ballDiameter = 2.0 * radius * scale;
  const CGFloat origin = (diameter - ballDiameter) / 2.0;
  // Put the ellipse outside the bitmap so only its offset shadow lands inside.
  SetBallGlow(bitmap, radius, CGSizeMake(-diameter, 0.0));
  CGContextFillEllipseInRect(bitmap,
                             CGRectMake(origin + diameter, origin, ballDiameter, ballDiameter));
  _ballGlow.reset(CGBitmapContextCreateImage(bitmap));
  CGContextRelease(bitmap);
  _ballGlowRadius = radius;
  _ballGlowScale = scale;
  return _ballGlow.get();
}

- (void)drawRect:(NSRect)dirtyRect {
  CGContextRef context = NSGraphicsContext.currentContext.CGContext;
  if (!_simulation) {
    CGContextSetRGBFillColor(context, 0.025, 0.028, 0.03, 1.0);
    CGContextFillRect(context, NSRectToCGRect(dirtyRect));
    return;
  }

  const GridGeometry grid(self.bounds, *_simulation);
  CGContextSetShouldAntialias(context, false);

  // Dim the territory colors without changing ownership or the simulation.
  const CGFloat territoryBrightness = _settings.darkAppearance ? 0.40 : 1.0;
  for (int row = 0; row < _simulation->rows(); ++row) {
    for (int column = 0; column < _simulation->columns(); ++column) {
      const NSRect cellRect = grid.cellRect(column, row);
      if (![self needsToDrawRect:NSInsetRect(cellRect, -1.0, -1.0)]) {
        continue;
      }
      const Cell &cell = _simulation->cell(column, row);
      const Color base = _simulation->colorForOwner(cell.owner);
      CGContextSetRGBFillColor(context, base.red * territoryBrightness,
                                  base.green * territoryBrightness,
                                  base.blue * territoryBrightness, 1.0);
      CGContextFillRect(context, cellRect);
    }
  }

  if (!_settings.showAgents) {
    return;
  }

  CGContextSaveGState(context);
  CGContextSetShouldAntialias(context, true);
  const bool dark = _settings.darkAppearance;
  const CGFloat brightness = dark ? 0.0 : 1.0;
  CGContextSetRGBFillColor(context, brightness, brightness, brightness * 0.98, 1.0);
  CGImageRef glow = dark ? nullptr : [self ballGlowForContext:context geometry:grid];
  const CGFloat paintRadius = [self ballPaintRadiusWithGeometry:grid];
  if (glow) {
    CGContextSetInterpolationQuality(context, kCGInterpolationNone);
  } else if (!dark) {
    SetBallGlow(context, grid.ballRadius, CGSizeZero);
  }
  for (const Agent &agent : _simulation->agents()) {
    const NSRect paintRect = grid.ballRect(agent, paintRadius);
    if (![self needsToDrawRect:NSInsetRect(paintRect, -1.0, -1.0)]) {
      continue;
    }
    if (glow) {
      // Only the glow is pixel-aligned. The ellipse below follows its fractional position.
      CGRect pixels = CGContextConvertRectToDeviceSpace(context, paintRect);
      pixels.origin.x = std::round(pixels.origin.x);
      pixels.origin.y = std::round(pixels.origin.y);
      CGContextDrawImage(context, CGContextConvertRectToUserSpace(context, pixels), glow);
    }
    CGContextFillEllipseInRect(context, grid.ballRect(agent, grid.ballRadius));
  }
  CGContextRestoreGState(context);
}

@end
