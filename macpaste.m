// Public Domain License 2016
//
// Simulate right-handed unix/linux X11 middle-mouse-click copy and paste.
//
// Like X11, macpaste keeps its own "selection" buffer, separate from the
// system clipboard (⌘C/⌘V). Selecting text copies it into that private
// buffer only; your clipboard is restored right after. Middle-click pastes
// the private buffer and then restores your clipboard again.
//
// References:
// http://stackoverflow.com/questions/3134901/mouse-tracking-daemon
// http://stackoverflow.com/questions/2379867/simulating-key-press-events-in-mac-os-x#2380280
//
// Compile with:
// clang -fobjc-arc -framework AppKit -framework ApplicationServices -o macpaste macpaste.m
//
// Start with:
// ./macpaste [-n] [-p]
//   -n  don't paste on middle click (paste via `killall -USR1 macpaste` instead)
//   -p  paste the selection as plain text only
//
// Terminate with Ctrl+C

#import <AppKit/AppKit.h>
#include <ApplicationServices/ApplicationServices.h>
#include <Carbon/Carbon.h> // kVK_ANSI_*
#include <sys/time.h> // gettimeofday

#define DOUBLE_CLICK_MILLIS 500
#define COPY_TIMEOUT_MILLIS 500   // how long to wait for the app to answer ⌘C
#define COPY_POLL_MILLIS 10
#define PASTE_RESTORE_MILLIS 300  // how long the app gets to read the pasteboard after ⌘V

// Tags events we post ourselves so our own tap ignores them.
#define MACPASTE_EVENT_TAG 0x6d6163706173LL // "macpas"

// Marker understood by clipboard managers (http://nspasteboard.org):
// do not record this pasteboard content in history.
static NSString * const kTransientType = @"org.nspasteboard.TransientType";

static char isDragging = 0;
static long long prevClickTime = 0;
static long long curClickTime = 0;
static int dontpaste = 0;
static int plainText = 0;

static CGEventTapLocation tapA = kCGAnnotatedSessionEventTap;
static CGEventTapLocation tapH = kCGHIDEventTap;
static CFMachPortRef eventTap;

// The X11-style selection buffer, owned by macpaste.
static NSArray<NSPasteboardItem *> *selection = nil;

// State of an in-flight copy or paste, so the user's clipboard can be restored.
static NSArray<NSPasteboardItem *> *savedClipboard = nil;
static NSTimer *pendingTimer = nil;
static NSInteger copyStartCount = 0;   // changeCount before ⌘C
static NSInteger pasteWriteCount = 0;  // changeCount after we put the selection on the clipboard
static enum { IDLE, COPYING, PASTING } state = IDLE;

static long long now() {
  struct timeval te;
  gettimeofday( & te, NULL );
  return te.tv_sec*1000LL + te.tv_usec/1000;
}

// Deep copy of pasteboard items. NSPasteboardItems can be written only once,
// so anything we want to keep or write again has to be cloned.
static NSArray<NSPasteboardItem *> *cloneItems( NSArray<NSPasteboardItem *> *items, BOOL onlyText ) {
  NSMutableArray *out = [NSMutableArray arrayWithCapacity:items.count];
  for ( NSPasteboardItem *item in items ) {
    NSPasteboardItem *copy = [[NSPasteboardItem alloc] init];
    BOOL any = NO;
    for ( NSString *type in item.types ) {
      if ( onlyText && ![type isEqualToString:NSPasteboardTypeString] ) continue;
      NSData *data = [item dataForType:type];
      if ( data ) { [copy setData:data forType:type]; any = YES; }
    }
    if ( any ) [out addObject:copy];
  }
  return out;
}

static void writeItems( NSArray<NSPasteboardItem *> *items ) {
  NSPasteboard *pb = [NSPasteboard generalPasteboard];
  [pb clearContents];
  if ( items.count ) [pb writeObjects:items];
}

// Finish whatever copy/paste is in flight and give the user back their clipboard.
static void finishPending() {
  [pendingTimer invalidate];
  pendingTimer = nil;
  NSPasteboard *pb = [NSPasteboard generalPasteboard];

  if ( state == COPYING ) {
    if ( pb.changeCount != copyStartCount ) {
      // The app answered ⌘C: take its data as our selection.
      selection = cloneItems( pb.pasteboardItems, NO );
      writeItems( savedClipboard );
    }
    // else: nothing was selected/copied; clipboard untouched.
  } else if ( state == PASTING ) {
    // Only restore if nobody else wrote to the clipboard in the meantime.
    if ( pb.changeCount == pasteWriteCount )
      writeItems( savedClipboard );
  }

  savedClipboard = nil;
  state = IDLE;
}

static void postKey( CGKeyCode key ) {
  CGEventSourceRef source = CGEventSourceCreate( kCGEventSourceStateCombinedSessionState );
  CGEventRef down = CGEventCreateKeyboardEvent( source, key, 1 );
  CGEventRef up   = CGEventCreateKeyboardEvent( source, key, 0 );
  CGEventSetFlags( down, kCGEventFlagMaskCommand );
  CGEventSetFlags( up, kCGEventFlagMaskCommand );
  CGEventSetIntegerValueField( down, kCGEventSourceUserData, MACPASTE_EVENT_TAG );
  CGEventSetIntegerValueField( up,   kCGEventSourceUserData, MACPASTE_EVENT_TAG );
  CGEventPost( tapA, down );
  CGEventPost( tapA, up );
  CFRelease( down );
  CFRelease( up );
  CFRelease( source );
}

static void clickAt( CGPoint p ) {
  CGEventRef down = CGEventCreateMouseEvent( NULL, kCGEventLeftMouseDown, p, kCGMouseButtonLeft );
  CGEventRef up   = CGEventCreateMouseEvent( NULL, kCGEventLeftMouseUp,   p, kCGMouseButtonLeft );
  CGEventSetIntegerValueField( down, kCGEventSourceUserData, MACPASTE_EVENT_TAG );
  CGEventSetIntegerValueField( up,   kCGEventSourceUserData, MACPASTE_EVENT_TAG );
  CGEventPost( tapH, down );
  CGEventPost( tapH, up );
  CFRelease( down );
  CFRelease( up );
}

static BOOL elementIsEditable( AXUIElementRef el ) {
  BOOL editable = NO;
  CFTypeRef role = NULL;
  if ( AXUIElementCopyAttributeValue( el, kAXRoleAttribute, &role ) == kAXErrorSuccess && role ) {
    NSString *r = (__bridge NSString *)role;
    editable = [r isEqualToString:(__bridge NSString *)kAXTextFieldRole] ||
               [r isEqualToString:(__bridge NSString *)kAXTextAreaRole]  ||
               [r isEqualToString:(__bridge NSString *)kAXComboBoxRole];
    CFRelease( role );
  }
  if ( !editable ) {
    // Web content (contenteditable, rich editors) marks editable nodes this way.
    CFTypeRef ancestor = NULL;
    if ( AXUIElementCopyAttributeValue( el, CFSTR( "AXEditableAncestor" ), &ancestor ) == kAXErrorSuccess && ancestor ) {
      editable = YES;
      CFRelease( ancestor );
    }
  }
  return editable;
}

// Is the UI element under this screen point (or one of its near ancestors) editable text?
static BOOL isEditableAt( CGPoint p ) {
  static AXUIElementRef systemWide = NULL;
  if ( !systemWide ) {
    systemWide = AXUIElementCreateSystemWide();
    AXUIElementSetMessagingTimeout( systemWide, 0.25 );
  }
  AXUIElementRef el = NULL;
  if ( AXUIElementCopyElementAtPosition( systemWide, p.x, p.y, &el ) != kAXErrorSuccess || !el )
    return NO;

  BOOL editable = NO;
  for ( int depth = 0; el && depth < 4 && !editable; depth++ ) {
    editable = elementIsEditable( el );
    CFTypeRef parent = NULL;
    if ( !editable &&
         AXUIElementCopyAttributeValue( el, kAXParentAttribute, &parent ) != kAXErrorSuccess )
      parent = NULL;
    CFRelease( el );
    el = (AXUIElementRef)parent;
  }
  if ( el ) CFRelease( el );
  return editable;
}

// Paste the selection buffer. If `event` is given, click there first to
// position the insertion cursor; otherwise paste at the current cursor.
static void paste( CGEventRef event ) {
  // Only click-and-paste into editable text. Elsewhere (links, tabs, ...)
  // leave the middle click to the app: our extra left click would e.g.
  // follow a link in the current page while the app opens it in a new tab.
  if ( event && !isEditableAt( CGEventGetLocation( event ) ) ) return;

  finishPending();
  if ( selection.count == 0 ) return;

  NSPasteboard *pb = [NSPasteboard generalPasteboard];
  savedClipboard = cloneItems( pb.pasteboardItems, NO );

  NSArray<NSPasteboardItem *> *items = cloneItems( selection, plainText );
  if ( items.count == 0 ) { savedClipboard = nil; return; }
  [items.firstObject setData:[NSData data] forType:kTransientType];
  writeItems( items );
  pasteWriteCount = pb.changeCount;
  state = PASTING;

  if ( event ) {
    clickAt( CGEventGetLocation( event ) );
    // Allow click events time to position cursor before pasting.
    usleep( 1000 );
  }
  postKey( kVK_ANSI_V );

  pendingTimer = [NSTimer scheduledTimerWithTimeInterval:PASTE_RESTORE_MILLIS / 1000.0
                                                 repeats:NO
                                                   block:^(NSTimer *t) { finishPending(); }];
}

// Copy the current selection into our private buffer, leaving the clipboard as it was.
static void copy() {
  finishPending();

  NSPasteboard *pb = [NSPasteboard generalPasteboard];
  savedClipboard = cloneItems( pb.pasteboardItems, NO );
  copyStartCount = pb.changeCount;
  state = COPYING;

  postKey( kVK_ANSI_C );

  // The app handles ⌘C asynchronously: poll until the clipboard changes.
  long long deadline = now() + COPY_TIMEOUT_MILLIS;
  pendingTimer = [NSTimer scheduledTimerWithTimeInterval:COPY_POLL_MILLIS / 1000.0
                                                 repeats:YES
                                                   block:^(NSTimer *t) {
    @autoreleasepool {
      if ( pb.changeCount != copyStartCount || now() > deadline )
        finishPending();
    }
  }];
}

static void recordClickTime() {
  prevClickTime = curClickTime;
  curClickTime = now();
}

static char isDoubleClick() {
  return ( curClickTime - prevClickTime ) < DOUBLE_CLICK_MILLIS;
}

static CGEventRef mouseCallback (
  CGEventTapProxy proxy,
  CGEventType type,
  CGEventRef event,
  void * refcon
) {
  @autoreleasepool {
    if ( type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput ) {
      CGEventTapEnable( eventTap, true );
      return event;
    }

    // Ignore the clicks we synthesize ourselves.
    if ( CGEventGetIntegerValueField( event, kCGEventSourceUserData ) == MACPASTE_EVENT_TAG )
      return event;

    switch ( type )
    {
      case kCGEventOtherMouseDown:
        if ( !dontpaste )
          paste( event );
        break;

      case kCGEventLeftMouseDown:
        recordClickTime();
        break;

      case kCGEventLeftMouseUp:
        if ( isDoubleClick() || isDragging )
          copy();
        isDragging = 0;
        break;

      case kCGEventLeftMouseDragged:
        isDragging = 1;
        break;

      default:
        break;
    }
  }

  // Pass on the event, we must not modify it anyway, we are a listener
  return event;
}

int main (
  int argc,
  char ** argv
) {
  @autoreleasepool {
    int c;
    while ( ( c = getopt( argc, argv, "np" ) ) != -1 )
      switch ( c )
      {
        case 'n': dontpaste = 1; break;
        case 'p': plainText = 1; break;
        default: break;
      }

#ifndef MACPASTE_BUILD
#define MACPASTE_BUILD "dev"
#endif
    NSLog( @"macpaste: build %s starting", MACPASTE_BUILD );

    // Listening needs Input Monitoring; posting ⌘C/⌘V needs Accessibility.
    // Without the latter, posted keystrokes are silently dropped, so ask for
    // both up front and log what is missing (see Console.app or `log stream`).
    if ( !CGPreflightListenEventAccess() ) {
      NSLog( @"macpaste: no Input Monitoring permission for %s", argv[0] );
      CGRequestListenEventAccess();
    }
    if ( !CGPreflightPostEventAccess() ) {
      NSLog( @"macpaste: no Accessibility permission for %s; copy/paste keystrokes will be dropped", argv[0] );
      CGRequestPostEventAccess();
    }

    // `killall -USR1 macpaste` pastes the selection at the current cursor.
    // Useful with -n, e.g. bound to a gesture in BetterTouchTool.
    signal( SIGUSR1, SIG_IGN );
    static dispatch_source_t usr1;
    usr1 = dispatch_source_create( DISPATCH_SOURCE_TYPE_SIGNAL, SIGUSR1, 0, dispatch_get_main_queue() );
    dispatch_source_set_event_handler( usr1, ^{ @autoreleasepool { paste( NULL ); } } );
    dispatch_resume( usr1 );

    // We want "other" mouse button click-release, such as middle or exotic.
    CGEventMask emask = CGEventMaskBit( kCGEventOtherMouseDown ) |
                        CGEventMaskBit( kCGEventLeftMouseDown )  |
                        CGEventMaskBit( kCGEventLeftMouseUp )    |
                        CGEventMaskBit( kCGEventLeftMouseDragged );

    eventTap = CGEventTapCreate(
      kCGSessionEventTap,          // Catch all events for current user session
      kCGTailAppendEventTap,       // Append to end of EventTap list
      kCGEventTapOptionListenOnly, // We only listen, we don't modify
      emask,
      & mouseCallback,
      NULL
    );
    if ( !eventTap ) {
      fprintf( stderr, "macpaste: could not create event tap. Grant Accessibility/Input Monitoring permission.\n" );
      return 1;
    }

    CFRunLoopSourceRef eventTapRLSrc = CFMachPortCreateRunLoopSource( kCFAllocatorDefault, eventTap, 0 );
    CFRunLoopAddSource( CFRunLoopGetCurrent(), eventTapRLSrc, kCFRunLoopDefaultMode );
  }

  // Keep the RunLoop running forever (also services timers and the main dispatch queue)
  CFRunLoopRun();

  return 0;
}
