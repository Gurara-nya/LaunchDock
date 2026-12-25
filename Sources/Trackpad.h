#import <Foundation/Foundation.h>
#ifdef __cplusplus
extern "C" {
#endif
BOOL LDStartPinch(void (^ _Nonnull callback)(double radius,double x,double y));
void LDStopPinch(void);
#ifdef __cplusplus
}
#endif
