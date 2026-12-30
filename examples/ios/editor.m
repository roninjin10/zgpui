// Native protocol checks based on gpui_platform_ios/src/ios/text_input.rs
// at 8033604e6b36. Test the real editor through public UIKit APIs.
#import <UIKit/UIKit.h>
#import <stdbool.h>

extern void zgpui_status(const char *message);

static UITextRange *oldRange;
static UITextPosition *oldPosition;
static int result;

static UIView<UITextInput> *responder(UIView *view) {
    for (UIView *child in view.subviews)
        if ([child conformsToProtocol:@protocol(UITextInput)])
            return (UIView<UITextInput> *)child;
    return nil;
}

bool zgpui_input_active(void *raw) {
    return responder((__bridge UIView *)raw).isFirstResponder;
}

static NSString *contents(id<UITextInput> input) {
    return [input textInRange:[input textRangeFromPosition:input.beginningOfDocument
                                               toPosition:input.endOfDocument]];
}

static const char *edit(UIView<UITextInput> *input) {
    if (!input.isFirstResponder || input.textInputView != input.superview ||
        input.hasText || !input.selectedTextRange.isEmpty) return "InitialResponder";
    [input insertText:@"a😀e\u0301👨‍👩‍👧‍👦"];
    UITextPosition *start = input.beginningOfDocument;
    UITextPosition *end = input.endOfDocument;
    if (!input.hasText || [input offsetFromPosition:start toPosition:end] != 16 ||
        [input comparePosition:end toPosition:start] != NSOrderedDescending ||
        [input positionFromPosition:start offset:-1] ||
        [input positionFromPosition:end offset:1]) return "UTF16Offsets";
    UITextPosition *one = [input positionFromPosition:start offset:1];
    UITextPosition *two = [input positionFromPosition:one inDirection:UITextLayoutDirectionRight offset:1];
    UITextPosition *three = [input positionFromPosition:start offset:3];
    if (!one || !two || !three) return "UTF16Positions";
    UITextRange *emoji = [input textRangeFromPosition:three toPosition:one];
    UITextRange *split = [input textRangeFromPosition:one toPosition:two];
    if (![[input textInRange:emoji] isEqualToString:@"😀"] || [input textInRange:split])
        return "SplitSurrogate";
    UITextRange *family = [input characterRangeByExtendingPosition:end inDirection:UITextLayoutDirectionLeft];
    if (![[input textInRange:family] isEqualToString:@"👨‍👩‍👧‍👦"]) return "GraphemeRange";
    [input deleteBackward];
    [input deleteBackward];
    if (![contents(input) isEqualToString:@"a😀"]) return "ComposedCharacterDeletion";
    input.selectedTextRange = emoji;
    if (![[input textInRange:input.selectedTextRange] isEqualToString:@"😀"]) return "Selection";
    [input setMarkedText:@"été" selectedRange:NSMakeRange(1, 1)];
    if (![[input textInRange:input.markedTextRange] isEqualToString:@"été"] ||
        ![[input textInRange:input.selectedTextRange] isEqualToString:@"t"]) return "MarkedText";
    [input setMarkedText:@"漢" selectedRange:NSMakeRange(1, 0)];
    [input unmarkText];
    if (input.markedTextRange || ![contents(input) isEqualToString:@"a漢"]) return "UnmarkText";
    oldPosition = input.endOfDocument;
    oldRange = [input textRangeFromPosition:input.beginningOfDocument toPosition:oldPosition];
    CGRect caret = [input caretRectForPosition:oldPosition];
    NSArray<UITextSelectionRect *> *rects = [input selectionRectsForRange:oldRange];
    if (caret.size.width < 1 || caret.size.height <= 0 ||
        [input firstRectForRange:oldRange].size.width <= 0 ||
        !rects.firstObject.containsStart || !rects.lastObject.containsEnd) return "CandidateGeometry";
    if (![input resignFirstResponder] || input.isFirstResponder) return "Resignation";
    return NULL;
}

static const char *checkSession(UIView<UITextInput> *input) {
    if (!input.isFirstResponder || !oldPosition || !oldRange) return "Refocus";
    if ([input textInRange:oldRange] || [input positionFromPosition:oldPosition offset:0] ||
        [input textRangeFromPosition:oldRange.start toPosition:oldRange.end] ||
        [input offsetFromPosition:input.beginningOfDocument toPosition:oldPosition] != 0)
        return "StaleRange";
    [input replaceRange:oldRange withText:@"invalid"];
    if (![contents(input) isEqualToString:@"a漢"]) return "StaleWrite";
    [input insertText:@"!"];
    if (![contents(input) isEqualToString:@"a漢!"]) return "CurrentWrite";
    oldPosition = nil;
    oldRange = nil;
    return NULL;
}

int zgpui_input_result(void) { return result; }

void zgpui_input_probe(void *raw, bool refocused) {
    UIView<UITextInput> *input = responder((__bridge UIView *)raw);
    result = 0;
    dispatch_async(dispatch_get_main_queue(), ^{
        const char *error = refocused ? checkSession(input) : edit(input);
        result = error ? -1 : 1;
        zgpui_status(error ?: (refocused ? "refocused" : "edited"));
    });
}
