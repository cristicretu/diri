// Measures the GPU driver memory macOS charges a process for its first render pass, and how long
// it stays after the GPU goes idle (docs/bench.md, round 4). No window.
// clang -fobjc-arc -O1 metal_driver_mem.m -o /tmp/mdm -framework Metal -framework Foundation
// /tmp/mdm 0      # one pass, then footprint every 250 ms
// /tmp/mdm 500    # a pass every 500 ms for 8 s
#import <Metal/Metal.h>
#include <unistd.h>
static long fpk(void) {
  char cmd[256]; snprintf(cmd, sizeof cmd, "footprint %d | egrep 'unmapped. .graphics' | awk '{v=$1; if ($2==\"MB\") v*=1024; print v}'", getpid());
  FILE *f = popen(cmd, "r"); long v = 0; if (f) { fscanf(f, "%ld", &v); pclose(f); } return v;
}
static void pass(id<MTLDevice> dev, id<MTLCommandQueue> q) {
  MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:256 height:256 mipmapped:NO];
  td.usage = MTLTextureUsageRenderTarget; td.storageMode = MTLStorageModePrivate;
  id<MTLTexture> t = [dev newTextureWithDescriptor:td];
  MTLRenderPassDescriptor *p = [MTLRenderPassDescriptor renderPassDescriptor];
  p.colorAttachments[0].texture = t; p.colorAttachments[0].loadAction = MTLLoadActionClear; p.colorAttachments[0].storeAction = MTLStoreActionStore;
  id<MTLCommandBuffer> cb = [q commandBuffer]; [[cb renderCommandEncoderWithDescriptor:p] endEncoding]; [cb commit]; [cb waitUntilCompleted];
}
int main(int argc, char **argv) {
  @autoreleasepool {
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    id<MTLCommandQueue> q = [dev newCommandQueue];
    int period_ms = atoi(argv[1]);
    pass(dev, q);
    if (period_ms == 0) {
      for (int i = 0; i < 12; i++) { usleep(250000); printf("t=%.2fs %ld KB\n", (i+1)*0.25, fpk()); fflush(stdout); }
    } else {
      for (int i = 0; i < 8000 / period_ms; i++) { usleep(period_ms*1000); pass(dev, q); }
      printf("rendering every %d ms for 8 s: %ld KB\n", period_ms, fpk());
    }
  }
}
