#import "DYMagpieLinks.h"

#include <arpa/inet.h>
#include <limits.h>
#include <zlib.h>

// Magpie reserves 32 of its 240 filename bytes for the image name.
static const NSUInteger MagpieMaximumPrefixLength = 208;

static BOOL ContainsOnlyCharacters(NSString *text, NSString *alphabet) {
	NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:alphabet];
	return text.length && [text rangeOfCharacterFromSet:allowed.invertedSet].location == NSNotFound;
}

static NSString *InflatedMagpieAddress(NSString *token) {
	if (!ContainsOnlyCharacters(token, @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")) return nil;
	NSString *base64 = [[token stringByReplacingOccurrencesOfString:@"-" withString:@"+"]
		stringByReplacingOccurrencesOfString:@"_" withString:@"/"];
	NSUInteger padding = (4 - base64.length % 4) % 4;
	if (padding == 3) return nil;
	base64 = [base64 stringByPaddingToLength:base64.length + padding withString:@"=" startingAtIndex:0];
	NSData *packed = [[NSData alloc] initWithBase64EncodedString:base64 options:0];
	if (!packed.length || ![[packed base64EncodedStringWithOptions:0] isEqualToString:base64]) return nil;

	// Each DEFLATE match consumes at least one bit and produces at most 258 bytes.
	// The bounded filename therefore also bounds this allocation, including malformed streams.
	NSMutableData *unpacked = [NSMutableData dataWithLength:packed.length * CHAR_BIT * 258];
	z_stream stream = {
		.next_in = (Bytef *)packed.bytes,
		.avail_in = (uInt)packed.length,
		.next_out = unpacked.mutableBytes,
		.avail_out = (uInt)unpacked.length,
	};
	if (inflateInit2(&stream, -MAX_WBITS) != Z_OK) return nil;
	BOOL complete = inflate(&stream, Z_FINISH) == Z_STREAM_END && stream.avail_in == 0;
	NSUInteger length = stream.total_out;
	inflateEnd(&stream);
	if (!complete) return nil;
	unpacked.length = length;
	return [[NSString alloc] initWithData:unpacked encoding:NSUTF8StringEncoding];
}

static NSURLComponents *SourcePageComponents(NSString *scheme, NSString *address) {
	if (!address.length || [address rangeOfCharacterFromSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].location != NSNotFound ||
		[address rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location != NSNotFound) return nil;

	NSRange authorityEnd = [address rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"/?#"]];
	NSString *authority = authorityEnd.location == NSNotFound ? address : [address substringToIndex:authorityEnd.location];
	NSUInteger hostLength = authority.length;
	// Foundation may display an IDN as encoded Unicode even when the saved host is punycode.
	// Validate the authority as saved, before comparing any parsed URL components.
	if ([authority hasPrefix:@"["]) {
		NSUInteger end = [authority rangeOfString:@"]"].location;
		struct in6_addr ipv6;
		if (end == NSNotFound || end <= 1 ||
			inet_pton(AF_INET6, [authority substringWithRange:NSMakeRange(1, end - 1)].UTF8String, &ipv6) != 1) return nil;
		hostLength = end + 1;
	} else {
		NSUInteger colon = [authority rangeOfString:@":"].location;
		if (colon != NSNotFound) hostLength = colon;
		NSString *host = [authority substringToIndex:hostLength];
		if (!ContainsOnlyCharacters(host, @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-!$&'()*+,;=~")) return nil;
	}

	NSURLComponents *page = [NSURLComponents componentsWithString:[NSString stringWithFormat:@"%@://%@", scheme, address]];
	if (!page.host.length || page.user != nil || page.password != nil) return nil;
	NSString *port = [authority substringFromIndex:hostLength];
	if (port.length && (![port hasPrefix:@":"] || !ContainsOnlyCharacters([port substringFromIndex:1], @"0123456789") ||
		!page.port || page.port.unsignedLongLongValue > 65535)) return nil;
	return page;
}

NSDictionary<NSString *, NSURL *> *DYMagpieLinksForFile(NSString *path) {
	NSString *filename = path.lastPathComponent;
	NSRange firstSeparator = [filename rangeOfString:@"~"];
	if (firstSeparator.location != 1 && firstSeparator.location != 2) return nil;
	NSString *kind = [filename substringToIndex:firstSeparator.location];
	NSString *scheme = nil;
	if ([kind isEqualToString:@"s"] || [kind isEqualToString:@"sz"]) scheme = @"https";
	else if ([kind isEqualToString:@"h"] || [kind isEqualToString:@"hz"]) scheme = @"http";
	if (!scheme) return nil;

	NSUInteger tokenStart = NSMaxRange(firstSeparator);
	NSRange secondSeparator = [filename rangeOfString:@"~" options:0 range:NSMakeRange(tokenStart, filename.length - tokenStart)];
	if (secondSeparator.location == NSNotFound || secondSeparator.location == tokenStart ||
		NSMaxRange(secondSeparator) > MagpieMaximumPrefixLength || NSMaxRange(secondSeparator) == filename.length) return nil;
	NSString *token = [filename substringWithRange:NSMakeRange(tokenStart, secondSeparator.location - tokenStart)];
	NSString *address = nil;
	if ([kind hasSuffix:@"z"]) {
		address = InflatedMagpieAddress(token);
	} else if (ContainsOnlyCharacters(token, @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-")) {
		address = [[token stringByReplacingOccurrencesOfString:@"_" withString:@"%"] stringByRemovingPercentEncoding];
	}
	if (!address) return nil;
	return DYSourceLinksForURLString([NSString stringWithFormat:@"%@://%@", scheme, address]);
}

NSDictionary<NSString *, NSURL *> *DYSourceLinksForURLString(NSString *string) {
	if (!string.length) return nil;
	NSRange separator = [string rangeOfString:@"://"];
	if (separator.location == NSNotFound) return nil;
	NSString *scheme = [string substringToIndex:separator.location].lowercaseString;
	if (![scheme isEqualToString:@"https"] && ![scheme isEqualToString:@"http"]) return nil;
	NSURLComponents *page = SourcePageComponents(scheme, [string substringFromIndex:NSMaxRange(separator)]);
	NSURL *pageURL = page.URL;
	if (!pageURL) return nil;

	if (page.percentEncodedPath.length <= 1 && page.percentEncodedQuery == nil && page.percentEncodedFragment == nil)
		return @{@"page": pageURL};
	NSURLComponents *origin = [page copy];
	origin.path = @"/";
	origin.query = nil;
	origin.fragment = nil;
	if (page.port && page.port.integerValue == ([scheme isEqualToString:@"https"] ? 443 : 80)) origin.port = nil;
	NSURL *websiteURL = origin.URL;
	if (!websiteURL) return @{@"page": pageURL};
	return @{@"page": pageURL, @"website": websiteURL};
}

NSURL *DYWebsiteForFolder(NSString *path) {
	// Magpie's site folders contain a hostname, with unsafe characters escaped as _HH.
	NSString *name = path.lastPathComponent;
	if (!ContainsOnlyCharacters(name, @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789.-_")) return nil;
	NSString *host = [[name stringByReplacingOccurrencesOfString:@"_" withString:@"%"] stringByRemovingPercentEncoding];
	if (!host.length || host.length > 253) return nil;
	struct in_addr ipv4;
	struct in6_addr ipv6;
	BOOL address = inet_pton(AF_INET, host.UTF8String, &ipv4) == 1 ||
		([host hasPrefix:@"["] && [host hasSuffix:@"]"] &&
		 inet_pton(AF_INET6, [host substringWithRange:NSMakeRange(1, host.length - 2)].UTF8String, &ipv6) == 1);
	if (!address) {
		NSString *domain = @"^([A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?\\.)+(?:[a-zA-Z]{2,63}|xn--[a-zA-Z0-9-]{1,59})$";
		if ([host rangeOfString:domain options:NSRegularExpressionSearch].location == NSNotFound) return nil;
	}
	return DYSourceLinksForURLString([NSString stringWithFormat:@"https://%@/", host])[@"page"];
}
