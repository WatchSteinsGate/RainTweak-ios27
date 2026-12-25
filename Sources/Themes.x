#import "Themes.h"

static NSDictionary *gSemanticColors = nil;
static NSDictionary *gRawColors      = nil;
static NSMutableSet *loggedColors    = nil;


static NSInteger getThemeIndex(void) {
    Class DCDTheme = NSClassFromString(@"DCDTheme");
    if (!DCDTheme)
        return 0;

    SEL themeIndexSelector = NSSelectorFromString(@"themeIndex");
    if (![DCDTheme respondsToSelector:themeIndexSelector])
        return 0;

    typedef NSInteger (*ThemeIndexFunc)(id, SEL);
    return ((ThemeIndexFunc)objc_msgSend)(DCDTheme, themeIndexSelector);
}

static NSString *camelToSnakeCase(NSString *input) {
    NSMutableString *output   = [NSMutableString string];
    NSCharacterSet *uppercase = [NSCharacterSet uppercaseLetterCharacterSet];

    for (NSUInteger i = 0; i < input.length; i++) {
        unichar c = [input characterAtIndex:i];
        if (i > 0 && [uppercase characterIsMember:c]) {
            [output appendString:@"_"];
        }
        [output appendFormat:@"%c", toupper(c)];
    }
    return output;
}

static void swizzleRawColorMethods(void) {
    Class targetClass = [UIColor class];
    if (!targetClass)
        return;

    BunnyLog(@"Processing %lu raw color methods", (unsigned long)gRawColors.count);

    for (NSString *key in gRawColors) {
        SEL selector          = NSSelectorFromString(key);
        Method existingMethod = class_getClassMethod(targetClass, selector);

        IMP implementation = imp_implementationWithBlock(^UIColor *(id self) {
            NSString *hexColor = gRawColors[key];
            UIColor *color     = hexToUIColor(hexColor);
            if (color && ![loggedColors containsObject:key]) {
                [loggedColors addObject:key];
                BunnyLog(@"Applied raw color: %@ -> %@", key, hexColor);
            }
            return color ?: [UIColor clearColor];
        });

        if (existingMethod) {
            method_setImplementation(existingMethod, implementation);
        } else {
            class_addMethod(object_getClass(targetClass), selector, implementation, "@16@0:8");
        }
    }
}

static void swizzleDCDThemeColorMethods(void) {
    Class targetClass = objc_getClass("DCDThemeColor");
    if (!targetClass)
        return;

    unsigned int methodCount = 0;
    Method *methods          = class_copyMethodList(object_getClass(targetClass), &methodCount);
    if (!methods)
        return;

    BunnyLog(@"Processing %lu semantic color methods", (unsigned long)gSemanticColors.count);
    loggedColors = [NSMutableSet new];

    for (unsigned int i = 0; i < methodCount; i++) {
        Method method = methods[i];
        char returnType[256];
        method_getReturnType(method, returnType, sizeof(returnType));
        if (strcmp(returnType, @encode(UIColor *)) != 0)
            continue;

        SEL selector   = method_getName(method);
        NSString *name = NSStringFromSelector(selector);
        IMP original   = method_getImplementation(method);

        IMP replacement = imp_implementationWithBlock(^UIColor *(id self) {
            NSString *snakeKey = camelToSnakeCase(name);
            NSArray *colors    = gSemanticColors[snakeKey];

            if (colors && [colors isKindOfClass:[NSArray class]]) {
                NSInteger themeIndex = getThemeIndex();
                if (themeIndex < colors.count) {
                    UIColor *color = hexToUIColor(colors[themeIndex]);
                    if (color) {
                        if (![loggedColors containsObject:name]) {
                            [loggedColors addObject:name];
                            BunnyLog(@"Applied theme color: %@ -> %@", name, colors[themeIndex]);
                        }
                        return color;
                    }
                }
            }
            return ((UIColor * (*)(id, SEL)) original)(self, selector);
        });

        method_setImplementation(method, replacement);
    }

    free(methods);
}

// Get current theme mode from NSUserDefaults (0 = dark, 1 = light)
int getMode() {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSNumber *mode = [defaults objectForKey:@"theme_mode"];
    return mode ? [mode intValue] : 0; // default to dark
}

NSDictionary* getCurrentTheme() {
   	NSFileManager *fileManager = [NSFileManager defaultManager];
   if (![fileManager fileExistsAtPath:CURRENT_THEME]) {
       BunnyLog(@"Theme file does not exist at: %@", CURRENT_THEME);
       return nil;
   }

   NSError *readError = nil;
   NSData *jsonData = [NSData dataWithContentsOfFile:CURRENT_THEME options:0 error:&readError];
   if (readError) {
       BunnyLog(@"Failed to read theme file: %@", readError);
       return nil;
   }

   NSError *jsonError = nil;
   NSDictionary *themeDict = [NSJSONSerialization JSONObjectWithData:jsonData options:0 error:&jsonError];
   if (jsonError) {
       BunnyLog(@"Failed to parse theme JSON: %@", jsonError);
       return nil;
   }

   BunnyLog(@"Theme loaded: %@", themeDict);
   return [themeDict copy];
}



// Returns a dictionary of semantic color names -> hex strings for the current mode
NSDictionary* getSemantic() {
    NSDictionary *theme = getCurrentTheme();
    if (!theme) {
        BunnyLog(@"No theme loaded");
        return nil;
    }

    NSDictionary *data = theme[@"data"];
    if (![data isKindOfClass:[NSDictionary class]]) {
        BunnyLog(@"Invalid theme data");
        return nil;
    }

    NSNumber *spec = data[@"spec"];
    NSDictionary *semanticSource = nil;

    if ([spec intValue] == 3) {
        NSDictionary *mainDict = data[@"main"];
        if ([mainDict isKindOfClass:[NSDictionary class]]) {
            semanticSource = mainDict[@"semantic"];
        }
    } else if ([spec intValue] == 2) {
        semanticSource = data[@"semanticColors"];
    } else if ([spec intValue] == 1 || !spec) {
        semanticSource = data[@"theme_color_map"];
    } else {
        BunnyLog(@"Unsupported theme spec: %@", spec);
        return nil;
    }

    if (![semanticSource isKindOfClass:[NSDictionary class]]) {
        BunnyLog(@"No semantic colors found");
        return nil;
    }

    int mode = getMode(); // 0 = dark, 1 = light

    NSMutableDictionary *result = [NSMutableDictionary dictionary];

    for (NSString *key in semanticSource) {
        id value = semanticSource[key];
        if ([value isKindOfClass:[NSArray class]]) {
            NSArray *arr = (NSArray *)value;
            id chosen = (arr.count > mode) ? arr[mode] : arr.firstObject;
            if ([chosen isKindOfClass:[NSString class]]) {
                result[key] = chosen;
            }
        } else if ([value isKindOfClass:[NSString class]]) {
            result[key] = value;
        } else if ([value isKindOfClass:[NSDictionary class]]) {
            id rawVal = ((NSDictionary *)value)[@"value"];
            if ([rawVal isKindOfClass:[NSString class]] && [rawVal hasPrefix:@"#"]) {
                result[key] = rawVal;
            }
        }
    }

    return [result copy];
}

UIColor* colorFromHexString(NSString *hexString) {
    if (![hexString isKindOfClass:[NSString class]]) return nil;

    NSString *cleaned = [[hexString stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] uppercaseString];
    if ([cleaned hasPrefix:@"#"]) {
        cleaned = [cleaned substringFromIndex:1];
    }

    unsigned long long hexValue = 0;
    NSScanner *scanner = [NSScanner scannerWithString:cleaned];
    if (![scanner scanHexLongLong:&hexValue]) return nil;

    CGFloat r = 0, g = 0, b = 0, a = 1.0;
    if (cleaned.length == 6) {
        r = ((hexValue & 0xFF0000) >> 16) / 255.0;
        g = ((hexValue & 0x00FF00) >> 8) / 255.0;
        b = (hexValue & 0x0000FF) / 255.0;
    } else if (cleaned.length == 8) {
        r = ((hexValue & 0xFF000000) >> 24) / 255.0;
        g = ((hexValue & 0x00FF0000) >> 16) / 255.0;
        b = ((hexValue & 0x0000FF00) >> 8) / 255.0;
        a = (hexValue & 0x000000FF) / 255.0;
    } else if (cleaned.length == 3) {
        r = (((hexValue & 0xF00) >> 8) * 17) / 255.0;
        g = (((hexValue & 0x0F0) >> 4) * 17) / 255.0;
        b = ((hexValue & 0x00F) * 17) / 255.0;
    } else {
        return nil;
    }

    return [UIColor colorWithRed:r green:g blue:b alpha:a];
}

UIColor* getColor(NSString *name, NSString *kind) {
    if ([kind isEqual:@"semantic"]) {
        NSDictionary *semanticColors = getSemantic();
        if (!semanticColors || ![semanticColors objectForKey:name]) {
            return NULL;
        }

        NSString *value = semanticColors[name];
        return colorFromHexString(value);
    }
    return nil;
}

static BOOL isIOS26OrNewer(void) {
    static BOOL result = NO;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSOperatingSystemVersion ver = [[NSProcessInfo processInfo] operatingSystemVersion];
        result = (ver.majorVersion >= 26);
    });
    return result;
}

//Perform Black Magic
BOOL isThemeLight(UIColor *color) {
    if (!color) return FALSE;
    CGFloat r = 0, g = 0, b = 0;
    [color getRed:&r green:&g blue:&b alpha:NULL];
    CGFloat luminance = 0.2126 * r + 0.7152 * g + 0.0722 * b;
    return luminance > 0.70;
}

static const NSInteger kRainKeyboardTintTag = 0x5241494E;

static UIColor *getActiveKeyboardColor(void) {
    return getColor(@"KEYBOARD", @"semantic") ?: getColor(@"BACKGROUND_PRIMARY", @"semantic");
}

static void applyModernKeyboardTint(UIView *view, UIColor *color, CGFloat alpha) {
    if (!view) return;

    UIView *tintView = [view viewWithTag:kRainKeyboardTintTag];
    if (!color) {
        [tintView removeFromSuperview];
        return;
    }

    if (!tintView) {
        tintView = [[UIView alloc] initWithFrame:view.bounds];
        tintView.tag = kRainKeyboardTintTag;
        tintView.userInteractionEnabled = NO;
        tintView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [view insertSubview:tintView atIndex:0];
    } else if (view.subviews.firstObject != tintView) {
        [view sendSubviewToBack:tintView];
    }

    tintView.frame = view.bounds;
    tintView.backgroundColor = [color colorWithAlphaComponent:alpha];
    tintView.layer.cornerRadius = view.layer.cornerRadius;
    tintView.layer.maskedCorners = view.layer.maskedCorners;
    tintView.clipsToBounds = YES;
}

@interface UIKeyboard : UIView
@end

@interface UIKeyboardDockView : UIView
@end

@interface UIKBBackdropView : UIView
@end

@interface TUIPredictionView : UIView
@end

@interface TUIEmojiSearchInputView : UIView
@end

@interface UIKBRenderConfig : NSObject
-(void)setLightKeyboard:(BOOL)light;
+(void)refreshKeyboard;
+(id)darkConfig;
+(id)defaultConfig;
+(id)defaultEmojiConfig;
+(id)lowQualityDarkConfig;
@end


%group KEYBOARD

	id originalKeyboardColor;

	%hook UIKBBackdropView
	- (void)didMoveToWindow {
		%orig;
		if (!isIOS26OrNewer()) return;

		UIColor *color = getActiveKeyboardColor();
		applyModernKeyboardTint(self, color, 0.72);
	}

	- (void)layoutSubviews {
		%orig;
		if (!isIOS26OrNewer()) return;

		UIColor *color = getActiveKeyboardColor();
		applyModernKeyboardTint(self, color, 0.72);
	}
	%end

	%hook UIKeyboard
	- (void)didMoveToWindow {
		%orig;

		UIColor *color = getActiveKeyboardColor();

		if (isIOS26OrNewer()) {
			[self setBackgroundColor:[UIColor clearColor]];
			if (@available(iOS 13.0, *)) {
				self.overrideUserInterfaceStyle = color
					? (isThemeLight(color) ? UIUserInterfaceStyleLight : UIUserInterfaceStyleDark)
					: UIUserInterfaceStyleUnspecified;
			}
			applyModernKeyboardTint(self, color, 0.65);
			return;
		}

		[%c(UIKBRenderConfig) refreshKeyboard];

		if (originalKeyboardColor == nil) {
			originalKeyboardColor = [self backgroundColor];
		}
		if (color != nil) {
			[self setBackgroundColor:color];
		} else {
			[self setBackgroundColor:originalKeyboardColor];
		}
	}

	- (void)layoutSubviews {
		%orig;
		if (!isIOS26OrNewer()) return;

		UIColor *color = getActiveKeyboardColor();
		applyModernKeyboardTint(self, color, 0.65);
	}

	%end

	%hook UIKeyboardDockView

	- (void)didMoveToWindow {
		%orig;

		UIColor *color = getActiveKeyboardColor();

		if (isIOS26OrNewer()) {
			[self setBackgroundColor:[UIColor clearColor]];
			if (@available(iOS 13.0, *)) {
				self.overrideUserInterfaceStyle = color
					? (isThemeLight(color) ? UIUserInterfaceStyleLight : UIUserInterfaceStyleDark)
					: UIUserInterfaceStyleUnspecified;
			}
			return;
		}

		if (originalKeyboardColor == nil) {
			originalKeyboardColor = [self backgroundColor];
		}
		if (color != nil) {
			[self setBackgroundColor:color];
		} else {
			[self setBackgroundColor:originalKeyboardColor];
		}
	}

	%end

	%hook UIKBRenderConfig

	- (void)setLightKeyboard:(BOOL)arg1 {
		if (isIOS26OrNewer()) {
			%orig;
			return;
		}
		%orig(isThemeLight(getActiveKeyboardColor()));
	}

	%new
	+(void)refreshKeyboard {
		if (isIOS26OrNewer()) return;
		[[self darkConfig] setLightKeyboard:TRUE];
		[[self defaultConfig] setLightKeyboard:TRUE];
		[[self defaultEmojiConfig] setLightKeyboard:TRUE];
		[[self lowQualityDarkConfig] setLightKeyboard:TRUE];
	}

	%end

	%hook TUIPredictionView
	- (void)didMoveToWindow {
		%orig;

		UIColor *color = getActiveKeyboardColor();

		if (isIOS26OrNewer()) {
			[self setBackgroundColor:[UIColor clearColor]];
			if (@available(iOS 13.0, *)) {
				self.overrideUserInterfaceStyle = color
					? (isThemeLight(color) ? UIUserInterfaceStyleLight : UIUserInterfaceStyleDark)
					: UIUserInterfaceStyleUnspecified;
			}
			return;
		}

		if (originalKeyboardColor == nil) {
			originalKeyboardColor = [self backgroundColor];
		}
		if (color != nil) {
			[self setBackgroundColor:color];

			for (UIView *subview in self.subviews) {
				[subview setBackgroundColor:color];
			}
		} else {
			[self setBackgroundColor:originalKeyboardColor];

			for (UIView *subview in self.subviews) {
				[subview setBackgroundColor:originalKeyboardColor];
			}
		}
	}
	%end

	%hook TUIEmojiSearchInputView

	- (void)didMoveToWindow {
		%orig;

		UIColor *color = getActiveKeyboardColor();

		if (isIOS26OrNewer()) {
			if (@available(iOS 13.0, *)) {
				self.overrideUserInterfaceStyle = color
					? (isThemeLight(color) ? UIUserInterfaceStyleLight : UIUserInterfaceStyleDark)
					: UIUserInterfaceStyleUnspecified;
			}
			applyModernKeyboardTint(self, color, 0.72);
			return;
		}

		if (originalKeyboardColor == nil) {
			originalKeyboardColor = [self backgroundColor];
		}
		if (color != nil) {
			[self setBackgroundColor:color];
		} else {
			[self setBackgroundColor:originalKeyboardColor];
		}
	}
	%end

%end

void initializeThemeColors(NSDictionary *semanticColors, NSDictionary *rawColors) {
    if (!semanticColors || !rawColors)
        return;

    BunnyLog(@"Initializing theme (%lu semantic colors, %lu raw colors)",
             (unsigned long)semanticColors.count, (unsigned long)rawColors.count);

    gSemanticColors = [semanticColors copy];
    gRawColors      = [rawColors copy];
    loggedColors    = [NSMutableSet new];

    swizzleDCDThemeColorMethods();
    swizzleRawColorMethods();
}

%ctor {

    NSBundle* bundle = [NSBundle bundleWithPath:@"/System/Library/PrivateFrameworks/TextInputUI.framework"];
	if (!bundle.loaded) [bundle load];

	%init(KEYBOARD);

}
