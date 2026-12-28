#import "Trackpad.h"
#import <IOKit/hid/IOHIDLib.h>
#import <IOKit/hid/IOHIDManager.h>
#import <dlfcn.h>
#include <algorithm>
#include <array>
#include <atomic>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <memory>
#include <mutex>
#include <unordered_map>
#include <vector>

// Supports both Apple's built-in trackpad (private MultitouchSupport SPI, loaded on demand)
// and standard USB/SPI HID multi-touch screens (public IOKit HID Digitizer UsagePage 0x0D / Usage 0x04).
// Only aggregate multi-finger geometry (centroid + spread radius) leaves this bridge; nothing is saved.
namespace {

constexpr double kReferenceTrackpadWidthMM = 160.0;
constexpr double kFallbackTouchAspect = 0.69;
constexpr double kFallbackTouchScaleX = 1.45;
constexpr int kMaxTouchSlots = 16;

// ============================================================================
// Part 1: Generic USB/SPI HID Multi-Touch Digitizer Descriptor & Report Parser
// ============================================================================

struct HIDBitField {
    uint32_t bitOffset = 0;
    uint16_t bitSize = 0;
    int32_t logicalMin = 0;
    int32_t logicalMax = 0;
    bool present = false;
    bool isSigned = false;
};

struct HIDFingerSlot {
    HIDBitField tipSwitch;
    HIDBitField inRange;
    HIDBitField confidence;
    HIDBitField contactID;
    HIDBitField x;
    HIDBitField y;
};

struct HIDTouchLayout {
    uint8_t reportID = 0;
    bool usesReportID = false;
    uint32_t reportBitLength = 0;
    double widthMM = 0.0;
    double heightMM = 0.0;
    HIDBitField contactCount;
    std::vector<HIDFingerSlot> slots;
    bool valid() const { return !slots.empty() && reportBitLength >= 24; }
};

struct RawTouchPoint {
    int32_t id = 0;
    double x = 0.0;
    double y = 0.0;
};

inline int32_t signExtend(uint32_t raw, uint8_t bytes) {
    if (bytes == 1) return static_cast<int8_t>(raw & 0xFFu);
    if (bytes == 2) return static_cast<int16_t>(raw & 0xFFFFu);
    return static_cast<int32_t>(raw);
}

inline int32_t hidUnitExponent(uint32_t raw) {
    int32_t nibble = static_cast<int32_t>(raw & 0x0Fu);
    return nibble >= 8 ? nibble - 16 : nibble;
}

inline double physicalSpanToMM(int32_t pMin, int32_t pMax, uint32_t unit, uint32_t unitExpRaw) {
    int64_t span = static_cast<int64_t>(pMax) - static_cast<int64_t>(pMin);
    if (span <= 0) return 0.0;
    // HID 1.11 linear length units: lower byte 0x11 = SI cm, 0x13 = English inches.
    uint32_t lengthSystem = unit & 0xFFu;
    double baseMM = 0.0;
    if (lengthSystem == 0x11u) baseMM = 10.0;
    else if (lengthSystem == 0x13u) baseMM = 25.4;
    else return 0.0;
    int32_t exp = hidUnitExponent(unitExpRaw);
    double mm = static_cast<double>(span) * baseMM * std::pow(10.0, static_cast<double>(exp));
    // Sanity range: 40 mm to 2000 mm (covers small touchpads up to large touch displays).
    return (mm >= 40.0 && mm <= 2000.0) ? mm : 0.0;
}

inline uint32_t extractBits(const uint8_t *buf, size_t len, uint32_t bitOffset, uint16_t bitSize) {
    if (bitSize == 0 || bitSize > 32) return 0;
    if ((bitOffset + bitSize + 7u) / 8u > len) return 0;
    uint32_t value = 0;
    for (uint16_t i = 0; i < bitSize; ++i) {
        uint32_t pos = bitOffset + i;
        uint32_t byteIdx = pos >> 3;
        uint32_t bitIdx = pos & 7u;
        if ((buf[byteIdx] >> bitIdx) & 1u) {
            value |= (1u << i);
        }
    }
    return value;
}

inline int32_t readField(const uint8_t *buf, size_t len, const HIDBitField &f) {
    uint32_t u = extractBits(buf, len, f.bitOffset, f.bitSize);
    if (f.isSigned && f.bitSize > 0 && f.bitSize < 32) {
        uint32_t signBit = 1u << (f.bitSize - 1);
        if (u & signBit) {
            u |= (~0u << f.bitSize);
        }
        return static_cast<int32_t>(u);
    }
    return static_cast<int32_t>(u);
}

HIDTouchLayout parseHIDTouchDescriptor(const uint8_t *data, size_t length) {
    HIDTouchLayout best;
    if (!data || length == 0) return best;

    struct GlobalState {
        uint32_t usagePage = 0;
        int32_t logicalMin = 0;
        int32_t logicalMax = 0;
        uint32_t logicalMaxRaw = 0;
        uint8_t logicalMaxBytes = 0;
        int32_t physicalMin = 0;
        int32_t physicalMax = 0;
        uint32_t physicalMaxRaw = 0;
        uint32_t unitExponent = 0;
        uint32_t unit = 0;
        uint32_t reportSize = 0;
        uint32_t reportCount = 0;
        uint8_t reportID = 0;
    };

    GlobalState g;
    std::vector<GlobalState> stack;
    std::vector<uint32_t> localUsages;
    bool hasUsageMin = false, hasUsageMax = false;
    uint32_t usageMin = 0, usageMax = 0;

    std::unordered_map<uint8_t, uint32_t> reportBits;
    std::unordered_map<uint8_t, HIDTouchLayout> layouts;
    bool anyReportID = false;

    struct CollectionFrame {
        uint32_t fullUsage = 0;
        bool isTouchScreenApp = false;
        bool isFinger = false;
        int fingerIndex = -1;
        uint8_t fingerReportID = 0;
    };
    std::vector<CollectionFrame> collections;

    auto insideTouchScreen = [&]() -> bool {
        for (const auto &c : collections) {
            if (c.isTouchScreenApp) return true;
        }
        return false;
    };
    auto currentFinger = [&]() -> CollectionFrame * {
        for (auto it = collections.rbegin(); it != collections.rend(); ++it) {
            if (it->isFinger) return &(*it);
        }
        return nullptr;
    };

    auto effectiveMax = [](int32_t lmin, int32_t lmaxSigned, uint32_t lmaxRaw) -> int32_t {
        if (lmin >= 0 && lmaxSigned < 0) {
            return static_cast<int32_t>(std::min<uint32_t>(lmaxRaw, 0x7FFFFFFFu));
        }
        return lmaxSigned;
    };

    size_t i = 0;
    while (i < length) {
        uint8_t prefix = data[i++];
        if (prefix == 0xFEu) {
            if (i + 2 > length) break;
            uint8_t dataLen = data[i];
            i += 2 + dataLen;
            continue;
        }
        uint8_t sizeCode = prefix & 0x03u;
        uint8_t bytes = (sizeCode == 3u) ? 4u : sizeCode;
        uint8_t type = (prefix >> 2) & 0x03u;
        uint8_t tag = (prefix >> 4) & 0x0Fu;
        if (i + bytes > length) break;
        uint32_t raw = 0;
        for (uint8_t b = 0; b < bytes; ++b) {
            raw |= static_cast<uint32_t>(data[i + b]) << (b * 8u);
        }
        i += bytes;
        int32_t sraw = bytes ? signExtend(raw, bytes) : 0;

        if (type == 1u) {
            // Global item
            switch (tag) {
                case 0: g.usagePage = raw; break;
                case 1: g.logicalMin = sraw; break;
                case 2: g.logicalMax = sraw; g.logicalMaxRaw = raw; g.logicalMaxBytes = bytes; break;
                case 3: g.physicalMin = sraw; break;
                case 4: g.physicalMax = sraw; g.physicalMaxRaw = raw; break;
                case 5: g.unitExponent = raw; break;
                case 6: g.unit = raw; break;
                case 7: g.reportSize = raw; break;
                case 8: g.reportID = static_cast<uint8_t>(raw & 0xFFu); anyReportID = true; break;
                case 9: g.reportCount = raw; break;
                case 10: stack.push_back(g); break;
                case 11:
                    if (!stack.empty()) { g = stack.back(); stack.pop_back(); }
                    break;
                default: break;
            }
        } else if (type == 2u) {
            // Local item
            uint32_t full = (bytes > 2) ? raw : ((g.usagePage << 16) | (raw & 0xFFFFu));
            switch (tag) {
                case 0: localUsages.push_back(full); break;
                case 1: usageMin = full; hasUsageMin = true; break;
                case 2: usageMax = full; hasUsageMax = true; break;
                default: break;
            }
        } else if (type == 0u) {
            // Main item
            if (tag == 10u) {
                // Collection
                uint32_t colUsage = !localUsages.empty() ? localUsages.front()
                                  : (hasUsageMin ? usageMin : (g.usagePage << 16));
                CollectionFrame frame;
                frame.fullUsage = colUsage;
                frame.isTouchScreenApp = (raw == 1u && colUsage == 0x000D0004u);
                frame.isFinger = insideTouchScreen() && (colUsage == 0x000D0022u);
                collections.push_back(frame);
            } else if (tag == 12u) {
                // End Collection
                if (!collections.empty()) collections.pop_back();
            } else if (tag == 8u) {
                // Input item
                uint32_t startBit = reportBits[g.reportID];
                uint32_t totalBits = g.reportSize * g.reportCount;
                reportBits[g.reportID] = startBit + totalBits;

                bool isConstant = (raw & 0x01u) != 0;
                if (!isConstant && insideTouchScreen() && g.reportSize > 0 && g.reportCount > 0) {
                    auto &layout = layouts[g.reportID];
                    layout.reportID = g.reportID;
                    layout.usesReportID = anyReportID;
                    layout.reportBitLength = reportBits[g.reportID];

                    // Build expanded usage list for this Input item
                    std::vector<uint32_t> expanded;
                    expanded.reserve(g.reportCount);
                    if (!localUsages.empty()) {
                        for (uint32_t idx = 0; idx < g.reportCount; ++idx) {
                            expanded.push_back(idx < localUsages.size() ? localUsages[idx] : localUsages.back());
                        }
                    } else if (hasUsageMin && hasUsageMax && usageMax >= usageMin) {
                        for (uint32_t idx = 0; idx < g.reportCount; ++idx) {
                            uint32_t u = usageMin + idx;
                            expanded.push_back(u <= usageMax ? u : usageMax);
                        }
                    }

                    int32_t effLogMax = effectiveMax(g.logicalMin, g.logicalMax, g.logicalMaxRaw);
                    int32_t effPhysMax = effectiveMax(g.physicalMin, g.physicalMax, g.physicalMaxRaw);
                    CollectionFrame *finger = currentFinger();

                    for (uint32_t idx = 0; idx < expanded.size(); ++idx) {
                        uint32_t u = expanded[idx];
                        HIDBitField field;
                        field.bitOffset = startBit + idx * g.reportSize;
                        field.bitSize = static_cast<uint16_t>(std::min<uint32_t>(g.reportSize, 32u));
                        field.logicalMin = g.logicalMin;
                        field.logicalMax = effLogMax;
                        field.present = true;
                        field.isSigned = g.logicalMin < 0;

                        if (finger) {
                            if (finger->fingerIndex < 0 || finger->fingerReportID != g.reportID) {
                                if (layout.slots.size() < kMaxTouchSlots) {
                                    finger->fingerIndex = static_cast<int>(layout.slots.size());
                                    finger->fingerReportID = g.reportID;
                                    layout.slots.emplace_back();
                                } else {
                                    finger->fingerIndex = -1;
                                }
                            }
                            if (finger->fingerIndex >= 0 && static_cast<size_t>(finger->fingerIndex) < layout.slots.size()) {
                                auto &slot = layout.slots[static_cast<size_t>(finger->fingerIndex)];
                                switch (u) {
                                    case 0x000D0042u: slot.tipSwitch = field; break;
                                    case 0x000D0032u: slot.inRange = field; break;
                                    case 0x000D0047u: slot.confidence = field; break;
                                    case 0x000D0051u: slot.contactID = field; break;
                                    case 0x00010030u:
                                        slot.x = field;
                                        if (layout.widthMM <= 0.0) {
                                            layout.widthMM = physicalSpanToMM(g.physicalMin, effPhysMax, g.unit, g.unitExponent);
                                        }
                                        break;
                                    case 0x00010031u:
                                        slot.y = field;
                                        if (layout.heightMM <= 0.0) {
                                            layout.heightMM = physicalSpanToMM(g.physicalMin, effPhysMax, g.unit, g.unitExponent);
                                        }
                                        break;
                                    default: break;
                                }
                            }
                        } else if (u == 0x000D0054u) {
                            layout.contactCount = field;
                        }
                    }
                }
            }
            // Reset local state after every Main item
            localUsages.clear();
            hasUsageMin = false;
            hasUsageMax = false;
        }
    }

    // Pick the report ID with the most valid finger slots (having X, Y, and TipSwitch)
    for (auto &kv : layouts) {
        auto &layout = kv.second;
        layout.slots.erase(
            std::remove_if(layout.slots.begin(), layout.slots.end(), [](const HIDFingerSlot &s) {
                return !(s.tipSwitch.present && s.x.present && s.y.present &&
                         s.x.logicalMax > s.x.logicalMin && s.y.logicalMax > s.y.logicalMin);
            }),
            layout.slots.end());
        if (layout.valid() && layout.slots.size() > best.slots.size()) {
            best = std::move(layout);
        }
    }
    return best;
}

// ============================================================================
// Part 2: Smooth 4/5-Finger Geometry Continuity Tracker (Touchscreen)
// ============================================================================

struct ClusterGeometry {
    double radius = 0.0;
    double x = 0.0;
    double y = 0.0;
};

ClusterGeometry computeCluster(const RawTouchPoint *pts, int count) {
    double sx = 0.0, sy = 0.0, s2 = 0.0;
    for (int i = 0; i < count; ++i) {
        sx += pts[i].x;
        sy += pts[i].y;
        s2 += pts[i].x * pts[i].x + pts[i].y * pts[i].y;
    }
    double inv = 1.0 / static_cast<double>(count);
    double cx = sx * inv;
    double cy = sy * inv;
    double r = std::sqrt(std::fmax(0.0, s2 * inv - cx * cx - cy * cy));
    return {r, cx, cy};
}

class TouchClusterDecoder {
public:
    explicit TouchClusterDecoder(HIDTouchLayout layout) : layout_(std::move(layout)) {
        if (layout_.widthMM > 0.0 && layout_.heightMM > 0.0) {
            scaleX_ = layout_.widthMM / kReferenceTrackpadWidthMM;
            scaleY_ = layout_.heightMM / kReferenceTrackpadWidthMM;
        } else {
            scaleX_ = kFallbackTouchScaleX;
            scaleY_ = kFallbackTouchScaleX * kFallbackTouchAspect;
        }
    }

    const HIDTouchLayout &layout() const { return layout_; }

    struct Output {
        bool emit = false;
        int32_t activeCount = 0;
        double radius = 0.0;
        double x = 0.0;
        double y = 0.0;
    };

    void reset() {
        tracking_ = false;
        hasSmooth_ = false;
        prevCount_ = 0;
        baseCount_ = 0;
        pendingExpected_ = 0;
        pendingSeen_ = 0;
        pendingActiveCount_ = 0;
    }

    Output feed(uint32_t reportID, const uint8_t *report, size_t length) {
        Output out;
        if (!layout_.valid() || !report || length == 0) return out;
        if (layout_.usesReportID && reportID != layout_.reportID) return out;

        const uint8_t *payload = report;
        size_t payloadLen = length;
        if (layout_.usesReportID && payloadLen > 0 && payload[0] == layout_.reportID) {
            // macOS IOKit includes the report ID prefix byte when the device uses report IDs.
            size_t expectedPayloadBytes = (layout_.reportBitLength + 7u) / 8u;
            if (payloadLen >= expectedPayloadBytes + 1) {
                payload += 1;
                payloadLen -= 1;
            }
        }
        if (payloadLen * 8u < layout_.reportBitLength) return out;

        // Determine if hybrid multi-report mode is active via ContactCount.
        int32_t reportContactCount = -1;
        if (layout_.contactCount.present) {
            reportContactCount = readField(payload, payloadLen, layout_.contactCount);
        }

        const int slotsPerReport = static_cast<int>(layout_.slots.size());
        bool isHybridStart = (reportContactCount > slotsPerReport);
        bool isHybridContinuation = (reportContactCount == 0 && pendingExpected_ > pendingSeen_);

        if (isHybridStart) {
            pendingExpected_ = reportContactCount;
            pendingSeen_ = 0;
            pendingActiveCount_ = 0;
        } else if (!isHybridContinuation) {
            pendingExpected_ = 0;
            pendingSeen_ = 0;
            pendingActiveCount_ = 0;
        }

        // First scan: check whether any active tip in this report asserts Confidence = 1
        // so we apply palm rejection safely without breaking screens that leave Confidence = 0.
        bool anyConfidenceOne = false;
        for (int s = 0; s < slotsPerReport; ++s) {
            const auto &slot = layout_.slots[static_cast<size_t>(s)];
            if (readField(payload, payloadLen, slot.tipSwitch) != 0 && slot.confidence.present) {
                if (readField(payload, payloadLen, slot.confidence) != 0) {
                    anyConfidenceOne = true;
                    seenConfidenceOne_ = true;
                }
            }
        }
        const bool enforceConfidence = seenConfidenceOne_ || anyConfidenceOne;

        RawTouchPoint localActive[kMaxTouchSlots];
        int localCount = 0;
        int slotsReadThisReport = slotsPerReport;
        if (pendingExpected_ > 0) {
            slotsReadThisReport = std::min(slotsPerReport, pendingExpected_ - pendingSeen_);
        }

        for (int s = 0; s < slotsReadThisReport; ++s) {
            const auto &slot = layout_.slots[static_cast<size_t>(s)];
            if (readField(payload, payloadLen, slot.tipSwitch) == 0) continue;
            if (enforceConfidence && slot.confidence.present &&
                readField(payload, payloadLen, slot.confidence) == 0) {
                continue;
            }
            int32_t rawX = readField(payload, payloadLen, slot.x);
            int32_t rawY = readField(payload, payloadLen, slot.y);
            double normX = static_cast<double>(rawX - slot.x.logicalMin) /
                           static_cast<double>(slot.x.logicalMax - slot.x.logicalMin);
            double normY = static_cast<double>(rawY - slot.y.logicalMin) /
                           static_cast<double>(slot.y.logicalMax - slot.y.logicalMin);
            if (!(normX >= -0.02 && normX <= 1.02 && normY >= -0.02 && normY <= 1.02)) continue;
            int32_t cid = slot.contactID.present ? readField(payload, payloadLen, slot.contactID) : (pendingSeen_ + s);
            if (localCount < kMaxTouchSlots) {
                localActive[localCount++] = {cid, normX * scaleX_, normY * scaleY_};
            }
        }

        const RawTouchPoint *framePts = localActive;
        int frameCount = localCount;

        if (pendingExpected_ > 0) {
            for (int k = 0; k < localCount && pendingActiveCount_ < kMaxTouchSlots; ++k) {
                pendingActive_[pendingActiveCount_++] = localActive[k];
            }
            pendingSeen_ += slotsReadThisReport;
            if (pendingSeen_ < pendingExpected_) {
                // Wait for remaining continuation reports in this hybrid frame.
                return out;
            }
            framePts = pendingActive_.data();
            frameCount = pendingActiveCount_;
            pendingExpected_ = 0;
            pendingSeen_ = 0;
            pendingActiveCount_ = 0;
        }

        out.activeCount = frameCount;
        // Accept 4 or 5 fingers on a touchscreen (iPadOS-style hand pinch/spread).
        const bool isGestureCount = (frameCount == 4 || frameCount == 5);
        if (!isGestureCount) {
            if (tracking_) {
                tracking_ = false;
                hasSmooth_ = false;
                prevCount_ = 0;
                baseCount_ = 0;
                out.emit = true;
                out.radius = 0.0;
                out.x = 0.0;
                out.y = 0.0;
            }
            return out;
        }

        // Sort current frame contacts by ContactID for deterministic set comparison.
        RawTouchPoint sorted[5];
        for (int k = 0; k < frameCount; ++k) sorted[k] = framePts[k];
        std::sort(sorted, sorted + frameCount, [](const RawTouchPoint &a, const RawTouchPoint &b) {
            return a.id < b.id;
        });

        ClusterGeometry rawGeo = computeCluster(sorted, frameCount);
        if (!tracking_) {
            tracking_ = true;
            setBaseline(sorted, frameCount, rawGeo, rawGeo);
            copyPrev(sorted, frameCount);
            lastEmitted_ = rawGeo;
        } else if (matchesBaselineIDs(sorted, frameCount)) {
            double scale = (baseRaw_.radius > 1e-6) ? (rawGeo.radius / baseRaw_.radius) : 1.0;
            lastEmitted_.radius = baseVirtual_.radius * scale;
            lastEmitted_.x = baseVirtual_.x + (rawGeo.x - baseRaw_.x);
            lastEmitted_.y = baseVirtual_.y + (rawGeo.y - baseRaw_.y);
            copyPrev(sorted, frameCount);
        } else {
            // Contact set changed (e.g. 4 -> 5 as 5th finger lands, or 5 -> 4 as one finger lifts).
            // Bridge smoothly via the shared contact IDs so radius/centroid never jumps artificially.
            RawTouchPoint sharedPrev[5], sharedCurr[5];
            int sharedCount = 0;
            for (int a = 0; a < frameCount; ++a) {
                for (int b = 0; b < prevCount_; ++b) {
                    if (sorted[a].id == prev_[b].id && sharedCount < 5) {
                        sharedCurr[sharedCount] = sorted[a];
                        sharedPrev[sharedCount] = prev_[b];
                        ++sharedCount;
                        break;
                    }
                }
            }
            ClusterGeometry bridged = lastEmitted_;
            if (sharedCount >= 3) {
                ClusterGeometry gPrev = computeCluster(sharedPrev, sharedCount);
                ClusterGeometry gCurr = computeCluster(sharedCurr, sharedCount);
                double incScale = (gPrev.radius > 1e-5) ? (gCurr.radius / gPrev.radius) : 1.0;
                incScale = std::clamp(incScale, 0.72, 1.38);
                bridged.radius = lastEmitted_.radius * incScale;
                bridged.x = lastEmitted_.x + (gCurr.x - gPrev.x);
                bridged.y = lastEmitted_.y + (gCurr.y - gPrev.y);
            }
            setBaseline(sorted, frameCount, rawGeo, bridged);
            copyPrev(sorted, frameCount);
            lastEmitted_ = bridged;
        }

        // Light exponential smoothing eliminates capacitive micro-jitter during slow
        // 4/5-finger pinches while adding < 4 ms latency at 120-240 Hz.
        if (!hasSmooth_) {
            smoothEmitted_ = lastEmitted_;
            hasSmooth_ = true;
        } else {
            constexpr double alpha = 0.65;
            smoothEmitted_.radius = smoothEmitted_.radius * (1.0 - alpha) + lastEmitted_.radius * alpha;
            smoothEmitted_.x = smoothEmitted_.x * (1.0 - alpha) + lastEmitted_.x * alpha;
            smoothEmitted_.y = smoothEmitted_.y * (1.0 - alpha) + lastEmitted_.y * alpha;
        }

        out.emit = true;
        out.radius = smoothEmitted_.radius;
        out.x = smoothEmitted_.x;
        out.y = smoothEmitted_.y;
        return out;
    }

private:
    bool matchesBaselineIDs(const RawTouchPoint *pts, int count) const {
        if (count != baseCount_) return false;
        for (int i = 0; i < count; ++i) {
            if (pts[i].id != baseIDs_[static_cast<size_t>(i)]) return false;
        }
        return true;
    }

    void setBaseline(const RawTouchPoint *pts, int count, ClusterGeometry rawGeo, ClusterGeometry virtualGeo) {
        baseCount_ = count;
        for (int i = 0; i < count; ++i) baseIDs_[static_cast<size_t>(i)] = pts[i].id;
        baseRaw_ = rawGeo;
        baseVirtual_ = virtualGeo;
    }

    void copyPrev(const RawTouchPoint *pts, int count) {
        prevCount_ = count;
        for (int i = 0; i < count; ++i) prev_[static_cast<size_t>(i)] = pts[i];
    }

    HIDTouchLayout layout_;
    double scaleX_ = kFallbackTouchScaleX;
    double scaleY_ = kFallbackTouchScaleX * kFallbackTouchAspect;
    bool seenConfidenceOne_ = false;
    bool tracking_ = false;

    std::array<RawTouchPoint, 5> prev_{};
    int prevCount_ = 0;
    std::array<int32_t, 5> baseIDs_{};
    int baseCount_ = 0;
    ClusterGeometry baseRaw_{};
    ClusterGeometry baseVirtual_{};
    ClusterGeometry lastEmitted_{};
    ClusterGeometry smoothEmitted_{};
    bool hasSmooth_ = false;

    // Hybrid multi-report accumulator
    int32_t pendingExpected_ = 0;
    int32_t pendingSeen_ = 0;
    std::array<RawTouchPoint, kMaxTouchSlots> pendingActive_{};
    int pendingActiveCount_ = 0;
};

// ============================================================================
// Part 3: Apple Built-in Trackpad Engine (MultitouchSupport private SPI)
// ============================================================================

using Device = const void *;
struct Contact {
    int32_t frame;
    double timestamp;
    int32_t identity, phase, finger, hand;
    float x, y;
    unsigned char rest[56];
};
static_assert(sizeof(Contact) == 96 && offsetof(Contact, x) == 32);
using FrameFn = void (*)(Device, const Contact *, int, double, int);

struct TrackpadAPI {
    void *lib = dlopen("/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport", RTLD_LOCAL | RTLD_LAZY);
    template <class T> T sym(const char *s) { return lib ? reinterpret_cast<T>(dlsym(lib, s)) : nullptr; }
    CFArrayRef (*list)() = sym<decltype(list)>("MTDeviceCreateList");
    bool (*builtIn)(Device) = sym<decltype(builtIn)>("MTDeviceIsBuiltIn");
    void (*add)(Device, FrameFn) = sym<decltype(add)>("MTRegisterContactFrameCallback");
    void (*remove)(Device, FrameFn) = sym<decltype(remove)>("MTUnregisterContactFrameCallback");
    int (*start)(Device, int) = sym<decltype(start)>("MTDeviceStart");
    int (*stop)(Device) = sym<decltype(stop)>("MTDeviceStop");
    bool (*running)(Device) = sym<decltype(running)>("MTDeviceIsRunning");
    bool valid() const { return list && builtIn && add && remove && start && stop && running; }
};
static TrackpadAPI &api() { static TrackpadAPI a; return a; }

// ============================================================================
// Part 4: Unified Session State (Trackpad + HID Touchscreen)
// ============================================================================

std::mutex gStateLock;
uint64_t gSessionID = 0;
void (^gNotify)(double, double, double, LDInputSourceMask) = nil;
void (^gAvailabilityChanged)(LDInputSourceMask) = nil;

std::atomic<Device> gTrackpadDevice{nullptr};
std::atomic_bool gTrackpadTracking{false};

struct HIDTouchSession {
    uint64_t id = 0;
    IOHIDManagerRef manager = nullptr;
    dispatch_queue_t queue = nullptr;
    std::atomic_bool stopped{false};
    std::mutex devicesLock;
    std::unordered_map<IOHIDDeviceRef, std::unique_ptr<TouchClusterDecoder>> devices;
};

HIDTouchSession *gActiveHIDSession = nullptr;
std::atomic<NSUInteger> gAvailableMask{LDInputSourceNone};

void emitFrame(uint64_t sessionID, double radius, double x, double y, LDInputSourceMask source) {
    void (^cb)(double, double, double, LDInputSourceMask) = nil;
    {
        std::lock_guard guard(gStateLock);
        if (sessionID != gSessionID || !gNotify) return;
        cb = gNotify;
    }
    cb(radius, x, y, source);
}

void updateAvailableMask(uint64_t sessionID, bool hasTrackpad, bool hasTouchscreen, bool notify) {
    LDInputSourceMask mask = LDInputSourceNone;
    if (hasTrackpad) mask |= LDInputSourceTrackpad;
    if (hasTouchscreen) mask |= LDInputSourceTouchscreen;
    NSUInteger prev = gAvailableMask.exchange(mask);
    if (!notify || prev == mask) return;
    void (^cb)(LDInputSourceMask) = nil;
    {
        std::lock_guard guard(gStateLock);
        if (sessionID != gSessionID || !gAvailabilityChanged) return;
        cb = gAvailabilityChanged;
    }
    cb(mask);
}

void trackpadFrame(Device dev, const Contact *contacts, int count, double, int) {
    if (dev != gTrackpadDevice.load() || (count < 4 && !gTrackpadTracking.load())) return;
    double sx = 0, sy = 0, s2 = 0;
    int n = 0;
    if (contacts && count >= 4 && count <= 10) {
        for (int i = 0; i < count; ++i) {
            const auto &c = contacts[i];
            if (c.phase < 3 || c.phase > 5) continue;
            if (!(c.x >= -0.02 && c.x <= 1.02 && c.y >= -0.02 && c.y <= 1.02)) continue;
            double x = c.x, y = c.y * 0.65;
            sx += x; sy += y; s2 += x * x + y * y; ++n;
        }
    }
    if (!gTrackpadTracking.exchange(n == 4) && n != 4) return;
    double x = sx / 4.0, y = sy / 4.0;
    double radius = (n == 4) ? std::sqrt(std::fmax(0.0, s2 / 4.0 - x * x - y * y)) : 0.0;
    uint64_t sid = 0;
    {
        std::lock_guard guard(gStateLock);
        if (dev != gTrackpadDevice.load()) return;
        sid = gSessionID;
    }
    emitFrame(sid, radius, x, y, LDInputSourceTrackpad);
}

void hidInputReportCallback(void *context, IOReturn result, void *sender, IOHIDReportType type,
                            uint32_t reportID, uint8_t *report, CFIndex reportLength) {
    if (result != kIOReturnSuccess || type != kIOHIDReportTypeInput || !context || !sender || !report || reportLength <= 0) {
        return;
    }
    auto *session = static_cast<HIDTouchSession *>(context);
    if (session->stopped.load()) return;
    TouchClusterDecoder::Output out;
    {
        std::lock_guard guard(session->devicesLock);
        auto it = session->devices.find(static_cast<IOHIDDeviceRef>(sender));
        if (it == session->devices.end() || !it->second) return;
        out = it->second->feed(reportID, report, static_cast<size_t>(reportLength));
    }
    if (out.emit) {
        emitFrame(session->id, out.radius, out.x, out.y, LDInputSourceTouchscreen);
    }
}

void attachTouchDevice(HIDTouchSession *session, IOHIDDeviceRef device) {
    if (!session || session->stopped.load() || !device) return;

    CFTypeRef descRef = IOHIDDeviceGetProperty(device, CFSTR(kIOHIDReportDescriptorKey));
    if (!descRef || CFGetTypeID(descRef) != CFDataGetTypeID()) return;
    CFDataRef descData = static_cast<CFDataRef>(descRef);
    HIDTouchLayout layout = parseHIDTouchDescriptor(CFDataGetBytePtr(descData), static_cast<size_t>(CFDataGetLength(descData)));
    if (!layout.valid()) return;

    bool hasTouch = false;
    {
        std::lock_guard guard(session->devicesLock);
        if (session->devices.find(device) != session->devices.end()) return;
        session->devices.emplace(device, std::make_unique<TouchClusterDecoder>(std::move(layout)));
        hasTouch = !session->devices.empty();
    }
    updateAvailableMask(session->id, gTrackpadDevice.load() != nullptr, hasTouch, true);
}

void detachTouchDevice(HIDTouchSession *session, IOHIDDeviceRef device) {
    if (!session || !device) return;
    bool hasTouch = false;
    {
        std::lock_guard guard(session->devicesLock);
        auto it = session->devices.find(device);
        if (it == session->devices.end()) return;
        session->devices.erase(it);
        hasTouch = !session->devices.empty();
    }
    if (!session->stopped.load()) {
        updateAvailableMask(session->id, gTrackpadDevice.load() != nullptr, hasTouch, true);
    }
}

void hidDeviceMatchedCallback(void *context, IOReturn result, void *, IOHIDDeviceRef device) {
    if (result != kIOReturnSuccess || !context) return;
    attachTouchDevice(static_cast<HIDTouchSession *>(context), device);
}

void hidDeviceRemovedCallback(void *context, IOReturn result, void *, IOHIDDeviceRef device) {
    if (result != kIOReturnSuccess || !context) return;
    detachTouchDevice(static_cast<HIDTouchSession *>(context), device);
}

bool startTrackpadDevice() {
    auto &a = api();
    if (!a.valid()) return false;
    CFArrayRef devices = a.list();
    if (!devices) return false;
    bool ok = false;
    for (CFIndex i = 0; i < CFArrayGetCount(devices); ++i) {
        auto dev = CFArrayGetValueAtIndex(devices, i);
        if (!dev || !a.builtIn(dev)) continue;
        CFRetain(dev);
        gTrackpadDevice.store(dev);
        a.add(dev, trackpadFrame);
        a.start(dev, 0);
        if (a.running(dev)) {
            ok = true;
            break;
        }
        gTrackpadDevice.store(nullptr);
        a.remove(dev, trackpadFrame);
        a.stop(dev);
        CFRelease(dev);
    }
    CFRelease(devices);
    return ok;
}

bool startHIDTouchscreens(uint64_t sessionID) {
    IOHIDManagerRef mgr = IOHIDManagerCreate(kCFAllocatorDefault, kIOHIDOptionsTypeNone);
    if (!mgr) return false;

    NSDictionary *touchScreenMatch = @{
        @(kIOHIDDeviceUsagePageKey): @(kHIDPage_Digitizer),
        @(kIOHIDDeviceUsageKey): @(kHIDUsage_Dig_TouchScreen)
    };
    IOHIDManagerSetDeviceMatching(mgr, (__bridge CFDictionaryRef)touchScreenMatch);

    IOReturn openRet = IOHIDManagerOpen(mgr, kIOHIDOptionsTypeNone);
    if (openRet != kIOReturnSuccess) {
        CFRelease(mgr);
        return false;
    }

    auto *session = new HIDTouchSession();
    session->id = sessionID;
    session->manager = mgr;
    dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
    session->queue = dispatch_queue_create("local.launchdock.hid.touch", attr);

    // Pre-probe currently connected devices synchronously so startup knows immediately if a touchscreen is attached.
    bool foundExisting = false;
    CFSetRef initialDevices = IOHIDManagerCopyDevices(mgr);
    if (initialDevices) {
        CFIndex count = CFSetGetCount(initialDevices);
        if (count > 0) {
            std::vector<const void *> items(static_cast<size_t>(count));
            CFSetGetValues(initialDevices, items.data());
            for (const void *item : items) {
                auto dev = static_cast<IOHIDDeviceRef>(const_cast<void *>(item));
                CFTypeRef descRef = IOHIDDeviceGetProperty(dev, CFSTR(kIOHIDReportDescriptorKey));
                if (descRef && CFGetTypeID(descRef) == CFDataGetTypeID()) {
                    CFDataRef descData = static_cast<CFDataRef>(descRef);
                    if (parseHIDTouchDescriptor(CFDataGetBytePtr(descData), static_cast<size_t>(CFDataGetLength(descData))).valid()) {
                        foundExisting = true;
                        break;
                    }
                }
            }
        }
        CFRelease(initialDevices);
    }

    IOHIDManagerRegisterDeviceMatchingCallback(mgr, hidDeviceMatchedCallback, session);
    IOHIDManagerRegisterDeviceRemovalCallback(mgr, hidDeviceRemovedCallback, session);
    IOHIDManagerRegisterInputReportCallback(mgr, hidInputReportCallback, session);
    IOHIDManagerSetDispatchQueue(mgr, session->queue);
    IOHIDManagerSetCancelHandler(mgr, ^{
        session->stopped.store(true);
        {
            std::lock_guard guard(session->devicesLock);
            session->devices.clear();
        }
        IOHIDManagerClose(session->manager, kIOHIDOptionsTypeNone);
        CFRelease(session->manager);
        session->manager = nullptr;
        delete session;
    });
    IOHIDManagerActivate(mgr);

    {
        std::lock_guard guard(gStateLock);
        gActiveHIDSession = session;
    }
    return foundExisting;
}

} // namespace

LDInputSourceMask LDAvailableTouchSources(void) {
    return static_cast<LDInputSourceMask>(gAvailableMask.load());
}

void LDStopPinch(void) {
    Device trackpadDev = gTrackpadDevice.exchange(nullptr);
    HIDTouchSession *hidSession = nullptr;
    {
        std::lock_guard guard(gStateLock);
        ++gSessionID;
        gNotify = nil;
        gAvailabilityChanged = nil;
        gTrackpadTracking.store(false);
        hidSession = gActiveHIDSession;
        gActiveHIDSession = nullptr;
    }
    gAvailableMask.store(LDInputSourceNone);

    if (trackpadDev) {
        api().remove(trackpadDev, trackpadFrame);
        api().stop(trackpadDev);
        CFRelease(trackpadDev);
    }
    if (hidSession) {
        hidSession->stopped.store(true);
        IOHIDManagerCancel(hidSession->manager);
    }
}

LDInputSourceMask LDStartTouchGestures(
    void (^callback)(double radius, double x, double y, LDInputSourceMask source),
    void (^availabilityChanged)(LDInputSourceMask availableSources)) {
    LDStopPinch();

    uint64_t sid = 0;
    {
        std::lock_guard guard(gStateLock);
        sid = ++gSessionID;
        gNotify = [callback copy];
        gAvailabilityChanged = availabilityChanged ? [availabilityChanged copy] : nil;
    }

    bool hasTrackpad = startTrackpadDevice();
    bool hasTouchscreen = startHIDTouchscreens(sid);
    updateAvailableMask(sid, hasTrackpad, hasTouchscreen, false);
    return static_cast<LDInputSourceMask>(gAvailableMask.load());
}

BOOL LDStartPinch(void (^callback)(double, double, double)) {
    LDInputSourceMask mask = LDStartTouchGestures(
        ^(double radius, double x, double y, LDInputSourceMask) {
            callback(radius, x, y);
        },
        nil);
    return mask != LDInputSourceNone;
}

void *LDTouchDecoderCreate(const uint8_t *descriptor, size_t length) {
    HIDTouchLayout layout = parseHIDTouchDescriptor(descriptor, length);
    if (!layout.valid()) return nullptr;
    return new TouchClusterDecoder(std::move(layout));
}

void LDTouchDecoderDestroy(void *decoder) {
    delete static_cast<TouchClusterDecoder *>(decoder);
}

LDTouchDecodeResult LDTouchDecoderFeed(void *decoder, uint32_t reportID, const uint8_t *report, size_t length) {
    LDTouchDecodeResult res{};
    if (!decoder) return res;
    auto *d = static_cast<TouchClusterDecoder *>(decoder);
    auto out = d->feed(reportID, report, length);
    res.valid = d->layout().valid();
    res.slotCount = static_cast<int32_t>(d->layout().slots.size());
    res.reportID = static_cast<int32_t>(d->layout().reportID);
    res.widthMM = d->layout().widthMM;
    res.heightMM = d->layout().heightMM;
    res.activeCount = out.activeCount;
    res.emitted = out.emit;
    res.radius = out.radius;
    res.x = out.x;
    res.y = out.y;
    return res;
}
