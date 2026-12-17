component {
	/**
	 * Creates a link to another page in your application.
	 * Pass in the name of a route to use your configured routes or a controller/action/key combination.
	 * Note: Pass any additional arguments like class, rel, and id, and the generated tag will also include those values as HTML attributes.
	 *
	 * [section: View Helpers]
	 * [category: Link Functions]
	 *
	 * @text The text content of the link.
	 * @route Name of a route that you have configured in config/routes.cfm.
	 * @controller Name of the controller to include in the URL.
	 * @action Name of the action to include in the URL.
	 * @key Key(s) to include in the URL.
	 * @params Any additional parameters to be set in the query string (example: wheels=cool&x=y). Please note that Wheels uses the & and = characters to split the parameters and encode them properly for you. However, if you need to pass in & or = as part of the value, then you need to encode them (and only them), example: a=cats%26dogs%3Dtrouble!&b=1.
	 * @anchor Sets an anchor name to be appended to the path.
	 * @onlyPath If true, returns only the relative URL (no protocol, host name or port).
	 * @host Set this to override the current host.
	 * @protocol Set this to override the current protocol.
	 * @port Set this to override the current port number.
	 * @href Pass a link to an external site here if you want to bypass the Wheels routing system altogether and link to an external URL.
	 * @encode [see:styleSheetLinkTag].
	 * @sanitizeHref When true, blank out caller-supplied `javascript:` / `data:` hrefs. Default false (B3: default deny is a public-behavior change).
	 */
	public string function linkTo(
		string text,
		string route = "",
		string controller = "",
		string action = "",
		any key = "",
		string params = "",
		string anchor = "",
		boolean onlyPath,
		string host,
		string protocol,
		numeric port,
		string href,
		any encode,
		boolean sanitizeHref
	) {
		$args(name = "linkTo", args = arguments);

		// look for passed in rest method
		if (StructKeyExists(arguments, "method")) {
			// if dealing with delete, keep robots from following link
			if (arguments.method == "delete") {
				if (!StructKeyExists(arguments, "rel")) {
					arguments.rel = "";
				}
				arguments.rel = ListAppend(arguments.rel, "nofollow", " ");
			}
		}

		local.encodeExcept = "";
		if (!StructKeyExists(arguments, "href")) {
			// Shallow copy is enough here (we only add/override top-level keys for URLFor);
			// Duplicate() would deep-clone model objects passed as `key` on every link.
			local.args = StructCopy(arguments);
			local.args.$encodeForHtmlAttribute = true;
			if (local.args.encode == "attributes") {
				local.args.encode = true;
			}
			// linkTo has already normalised its arguments via $args above, so tell URLFor to skip
			// its redundant generic $args pass (it still applies its own set(functionName="URLFor")
			// defaults). #4151.
			local.args.$argsResolved = true;
			arguments.href = uRLFor(argumentCollection = local.args);
			local.encodeExcept = "href";
		} else if (IsBoolean(arguments.sanitizeHref) && arguments.sanitizeHref) {
			// Opt-in fail-closed gate. Default sanitizeHref=false keeps
			// javascript:/data: hrefs working (B3 public-behavior escalation).
			arguments.href = $sanitizeLinkToHref(arguments.href);
		}
		if (!StructKeyExists(arguments, "text")) {
			arguments.text = arguments.href;
		}
		local.skip = "text,route,controller,action,key,params,anchor,onlyPath,host,protocol,port,encode,sanitizeHref";
		if (Len(arguments.route)) {
			// variables passed in as route arguments should not be added to the html element
			local.skip = ListAppend(local.skip, $routeVariables(argumentCollection = arguments));
		}
		return $element(
			name = "a",
			skip = local.skip,
			content = arguments.text,
			attributes = arguments,
			encode = arguments.encode,
			encodeExcept = local.encodeExcept
		);
	}

	/**
	 * Opt-in fail-closed href gate for `linkTo(href=)`. Strips javascript:
	 * and data: schemes (case-insensitive, optional whitespace before `:`).
	 * Default `sanitizeHref=false` leaves those hrefs unchanged.
	 */
	public string function $sanitizeLinkToHref(required string href) {
		local.trimmed = Trim(arguments.href);
		// Plain prefix scan, not ReFindNoCase over the href: Adobe CF 2023 u27
		// returns no match above ~64KB (#4763), and an href can carry a long query.
		// Equivalent to ^(javascript|data)\s*: (the scheme must be followed by
		// optional ASCII whitespace and a colon).
		local.i = 1;
		local.schemeLength = 0;
		if (Len(local.trimmed) >= 10 && CompareNoCase(Left(local.trimmed, 10), "javascript") == 0) {
			local.schemeLength = 10;
		} else if (Len(local.trimmed) >= 4 && CompareNoCase(Left(local.trimmed, 4), "data") == 0) {
			local.schemeLength = 4;
		}
		if (local.schemeLength) {
			local.i = local.schemeLength + 1;
			local.n = Len(local.trimmed);
			while (local.i <= local.n) {
				local.ch = Mid(local.trimmed, local.i, 1);
				if (
					local.ch != " "
					&& local.ch != Chr(9)
					&& local.ch != Chr(10)
					&& local.ch != Chr(11)
					&& local.ch != Chr(12)
					&& local.ch != Chr(13)
				) {
					break;
				}
				local.i++;
			}
			if (local.i <= local.n && Mid(local.trimmed, local.i, 1) == ":") {
				return "";
			}
		}
		return arguments.href;
	}

	/**
	 * Internal function. Reports whether the ambient route name from
	 * `request.wheels.params` can safely be adopted as paginationLinks()'s own
	 * `route` (#3638).
	 *
	 * Two things have to hold. The name must resolve to exactly one configured
	 * route: a multi-candidate name such as `wildcard` (one candidate per method x
	 * pattern) cannot be disambiguated by `$findRoute()` without an HTTP method or
	 * path variables, and paginationLinks() supplies neither, so the adoption used
	 * to throw `Wheels.RouteNotFound` — a whole-page 404 in production, where the
	 * route error path aborts. And every path variable the chosen route requires
	 * must already be present in `args`, because `URLFor()` throws
	 * `Wheels.IncorrectRoutingArguments` for an adopted route with an unsupplied
	 * variable. When either check fails, the caller leaves `route` unset and
	 * `URLFor()` builds the controller/action URL instead.
	 */
	public boolean function $canAdoptAmbientRoute(required string route, required struct args) {
		if (!Len(arguments.route) || !StructKeyExists(application.wheels, "namedRoutePositions")) {
			return false;
		}
		if (!StructKeyExists(application.wheels.namedRoutePositions, arguments.route)) {
			return false;
		}
		local.positions = application.wheels.namedRoutePositions[arguments.route];
		if (Find(",", local.positions)) {
			return false;
		}
		local.route = application.wheels.routes[ListGetAt(local.positions, 1)];
		if (!StructKeyExists(local.route, "foundvariables")) {
			return true;
		}
		local.iEnd = ListLen(local.route.foundvariables);
		for (local.i = 1; local.i <= local.iEnd; local.i++) {
			local.variable = ListGetAt(local.route.foundvariables, local.i);
			if (!StructKeyExists(arguments.args, local.variable) || !Len(arguments.args[local.variable])) {
				return false;
			}
		}
		return true;
	}

	/**
	 * Creates a form containing a single button that submits to the URL. Note: Pass any additional arguments by prefixing them with "input" like inputClass, inputRel, and inputId, and the generated tag will also include those values as HTML attributes.
	 * The URL is built the same way as the `linkTo` function.
	 *
	 * [section: View Helpers]
	 * [category: Link Functions]
	 *
	 * @text The text content of the button.
	 * @image If you want to use an image for the button pass in the link to it here (relative from the `images` folder).
	 * @route [see:URLFor].
	 * @controller [see:URLFor].
	 * @action [see:URLFor].
	 * @key [see:URLFor].
	 * @params [see:URLFor].
	 * @anchor [see:URLFor].
	 * @method [see:startFormTag].
	 * @onlyPath [see:URLFor].
	 * @host [see:URLFor].
	 * @protocol [see:URLFor].
	 * @port [see:URLFor].
	 * @encode [see:styleSheetLinkTag].
	 * @authenticityToken [see:startFormTag].
	 */
	public string function buttonTo(
		string text,
		string image,
		string route = "",
		string controller = "",
		string action = "",
		any key = "",
		string params = "",
		string anchor = "",
		string method,
		boolean onlyPath,
		string host,
		string protocol,
		numeric port,
		any encode,
		boolean authenticityToken = true
	) {
		local.method = "post";
		$args(name = "buttonTo", args = arguments);
		// authenticityToken = false leaves the hidden token field out (#3959). Use it for
		// every form in cached markup that other visitors receive: a stored field would
		// hand them the token of the session that warmed the cache. The token then comes
		// at request time, in the X-CSRF-Token header (Turbo sends it from
		// csrfMetaTags(); a fetch() must set it) or via a script that copies the meta tag
		// into the form on submit. Removed from arguments so it never reaches URLFor()
		// or the element's attributes.
		local.includeToken = arguments.authenticityToken;
		StructDelete(arguments, "authenticityToken");
		local.content = "";
		if (StructKeyExists(arguments, "method")) {
			if (!ListFindNoCase("post,get", arguments.method)) {
				local.methodField = hiddenFieldTag(name = "_method", value = arguments.method);
				// Delete the id="_method" part of the string.
				// There could be multiple forms on a page and duplicate "id" attributes are not allowed in HTML.
				local.methodField = Replace(local.methodField, ' id="_method" ', " ");
				local.content &= local.methodField;
			} else if (arguments.method == "get") {
				local.method = "get";
			}
		}
		// Route resolution below must use the caller's real verb (delete/put/patch),
		// not the spoofed HTML form method. Singular member routes have no POST
		// candidate, so passing "post" to URLFor / $findRoute threw
		// Wheels.RouteNotFound (issue #3551). The spoofed form method is applied just
		// before the form element is rendered.
		// Shallow copy for the same reason as in linkTo() above.
		local.args = StructCopy(arguments);
		local.args.$encodeForHtmlAttribute = true;
		if (local.args.encode == "attributes") {
			local.args.encode = true;
		}
		arguments.action = uRLFor(argumentCollection = local.args);
		local.encodeExcept = "action";
		local.args = $innerArgs(name = "input", args = arguments);
		local.args.image = arguments.image;
		local.args.encode = arguments.encode;
		local.content &= buttonTag(argumentCollection = local.args, content = arguments.text);
		local.skip = "image,text,route,controller,key,params,anchor,onlyPath,host,protocol,port,encode";
		if (Len(arguments.route)) {
			// variables passed in as route arguments should not be added to the html element
			local.skip = ListAppend(local.skip, $routeVariables(argumentCollection = arguments));
		}
		// The form element itself submits with the spoofed HTML method (post, or get for
		// get requests); the real verb for put/patch/delete is carried in the hidden
		// `_method` field added above.
		arguments.method = local.method;
		local.encode = $coerceEncode(arguments.encode, "attributes");
		if ($isRequestProtectedFromForgery() && ListFindNoCase("post,put,patch,delete", arguments.method) && local.includeToken) {
			local.content &= authenticityTokenField();
		}
		return $element(
			name = "form",
			skip = local.skip,
			content = local.content,
			attributes = arguments,
			encode = local.encode,
			encodeExcept = local.encodeExcept
		);
	}

	/**
	 * Creates a `mailto` link tag to the specified email address, which is also used as the name of the link unless name is specified.
	 *
	 * [section: View Helpers]
	 * [category: Link Functions]
	 *
	 * @emailAddress The email address to link to.
	 * @name A string to use as the link text ("Joe" or "Support Department", for example).
	 * @encode [see:styleSheetLinkTag].
	 */
	public string function mailTo(required string emailAddress, string name = "", any encode) {
		$args(name = "mailTo", reserved = "href", args = arguments);
		arguments.href = "mailto:" & arguments.emailAddress;
		local.content = Len(arguments.name) ? arguments.name : arguments.emailAddress;
		return $element(
			name = "a",
			skip = "emailAddress,name,encode",
			content = local.content,
			attributes = arguments,
			encode = arguments.encode
		);
	}

	/**
	 * Builds and returns a string containing links to pages based on a paginated query.
	 * Uses `linkTo()` internally to build the link, so you need to pass in a route name or a controller/action/key combination.
	 * All other `linkTo()` arguments can be supplied as well, in which case they are passed through directly to `linkTo()`.
	 * If you have paginated more than one query in the controller, you can use the handle argument to reference them. (Don't forget to pass in a handle to the `findAll()` function in your controller first.)
	 *
	 * [section: View Helpers]
	 * [category: Link Functions]
	 *
	 * @windowSize The number of page links to show around the current page.
	 * @alwaysShowAnchors Whether or not links to the first and last page should always be displayed.
	 * @anchorDivider String to place next to the anchors on either side of the list.
	 * @linkToCurrentPage Whether or not the current page should be linked to.
	 * @prepend String or HTML to be prepended before result.
	 * @append String or HTML to be appended after result.
	 * @prependToPage String or HTML to be prepended before each page number.
	 * @addActiveClassToPrependedParent Whether or not to add an active class to the parent element of the current page link (requires prependToPage to contain a class attribute).
	 * @prependOnFirst Whether or not to prepend the prependToPage string on the first page in the list.
	 * @prependOnAnchor Whether or not to prepend the prependToPage string on the anchors.
	 * @appendToPage String or HTML to be appended after each page number.
	 * @appendOnLast Whether or not to append the appendToPage string on the last page in the list.
	 * @appendOnAnchor Whether or not to append the appendToPage string on the anchors.
	 * @classForCurrent Class name for the current page number (if linkToCurrentPage is true, the class name will go on the a element. If not, a span element will be used).
	 * @handle The handle given to the query that the pagination links should be displayed for.
	 * @name The name of the param that holds the current page number.
	 * @showSinglePage Will show a single page when set to true. (The default behavior is to return an empty string when there is only one page in the pagination).
	 * @pageNumberAsParam Decides whether to link the page number as a param or as part of a route. (The default behavior is true).
	 * @encode [see:styleSheetLinkTag].
	 */
	public string function paginationLinks(
		numeric windowSize,
		boolean alwaysShowAnchors,
		string anchorDivider,
		boolean linkToCurrentPage,
		string prepend,
		string append,
		string prependToPage,
		boolean addActiveClassToPrependedParent,
		boolean prependOnFirst,
		boolean prependOnAnchor,
		string appendToPage,
		boolean appendOnLast,
		boolean appendOnAnchor,
		string classForCurrent,
		string handle = "query",
		string name,
		boolean showSinglePage,
		boolean pageNumberAsParam,
		any encode
	) {
		// Per-request short-circuit (#2714); the once-per-application logging and
		// registration policy lives in the shared $deprecated() helper.
		if (!StructKeyExists(request.wheels, "$paginationLinksDeprecationLogged")) {
			request.wheels.$paginationLinksDeprecationLogged = true;
			$deprecated(
				feature = "paginationLinks",
				message = "paginationLinks() is deprecated and will be removed in a future release. Use paginationNav() instead (or compose the individual helpers: firstPageLink/previousPageLink/pageNumberLinks/nextPageLink/lastPageLink).",
				docUrl = "https://github.com/wheels-dev/wheels/issues/1930"
			);
		}

		/* To fix the bug below:
			https://github.com/wheels-dev/wheels/issues/942

			The paginationLinks() function does not set the correct URL on the anchor tag if route is not passed in. Added condition to default the route, if it is not passed in, to the route defined in the request.wheels.params, if the action is index.

			The ambient name is only adopted when it can actually be resolved from
			here (#3638): paginationLinks() passes neither an HTTP method nor the
			current request's route variables, so an ambiguous name (the six
			`wildcard` candidates) or a route with unsupplied path variables would
			throw instead of rendering the pagination.
		*/
		if (!StructKeyExists(arguments, "route")) {
			if(structKeyExists(request.wheels, 'params') AND structKeyExists(request.wheels.params, 'route')) {
				if(request.wheels.params.action EQ "index"){
					if ($canAdoptAmbientRoute(route = request.wheels.params.route, args = arguments)) {
						arguments.route = request.wheels.params.route;
					}
				}
			}
		}

		$args(name = "paginationLinks", args = arguments);
		if (StructKeyExists(arguments, "params") && isStruct(arguments.params)) {
			arguments.params = $paramsToQueryString(arguments.params);
		}
		local.skipArgs = "windowSize,alwaysShowAnchors,anchorDivider,linkToCurrentPage,prepend,append,prependToPage,addActiveClassToPrependedParent,prependOnFirst,prependOnAnchor,appendToPage,appendOnLast,appendOnAnchor,classForCurrent,handle,name,showSinglePage,pageNumberAsParam";
		local.linkToArguments = Duplicate(arguments);
		local.skipArgsArray = ListToArray(local.skipArgs);
		local.iEnd = ArrayLen(local.skipArgsArray);
		for (local.i = 1; local.i <= local.iEnd; local.i++) {
			StructDelete(local.linkToArguments, local.skipArgsArray[local.i]);
		}
		local.currentPage = pagination(arguments.handle).currentPage;
		local.totalPages = pagination(arguments.handle).totalPages;
		local.start = "";
		local.middle = "";
		local.end = "";
		if (StructKeyExists(arguments, "route") && Len(arguments.route)) {
			// when a route name is specified and the name argument is part
			// of the route variables specified, we need to force the
			// arguments.pageNumberAsParam to be false
			local.routeConfig = $findRoute(argumentCollection = arguments);
			if (ListFindNoCase(local.routeConfig.foundvariables, arguments.name)) {
				arguments.pageNumberAsParam = false;
			}
		}

		// Encode all prepend / append type arguments if specified.
		$encodeArgsForHtml(args = arguments, keys = "prepend,prependToPage,append,appendToPage,anchorDivider");

		if (arguments.showSinglePage || local.totalPages > 1) {
			local.sanitizedAppend = $paginationSanitizeWrapper(arguments.appendToPage);
			if (Len(arguments.prepend)) {
				local.start &= arguments.prepend;
			}
			// Sanitize prependToPage before first/last anchors AND the middle
			// loop. alwaysShowAnchors previously concatenated the raw string.
			local.sanitizedPrepend = $paginationSanitizeWrapper(arguments.prependToPage);
			if (arguments.alwaysShowAnchors) {
				if ((local.currentPage - arguments.windowSize) > 1) {
					local.start &= $paginationAnchorLink(
						linkToArguments = local.linkToArguments,
						args = arguments,
						pageNumber = 1,
						sanitizedPrepend = local.sanitizedPrepend,
						sanitizedAppend = local.sanitizedAppend
					);
					local.start &= arguments.anchorDivider;
				}
			}

			local.middle = $paginationWindowMiddle(
				linkToArguments = local.linkToArguments,
				args = arguments,
				currentPage = local.currentPage,
				totalPages = local.totalPages,
				sanitizedPrepend = local.sanitizedPrepend,
				sanitizedAppend = local.sanitizedAppend
			);
			if (arguments.alwaysShowAnchors) {
				if (local.totalPages > (local.currentPage + arguments.windowSize)) {
					local.end &= arguments.anchorDivider;
					local.end &= $paginationAnchorLink(
						linkToArguments = local.linkToArguments,
						args = arguments,
						pageNumber = local.totalPages,
						sanitizedPrepend = local.sanitizedPrepend,
						sanitizedAppend = local.sanitizedAppend
					);
				}
			}
			if (Len(arguments.append)) {
				local.end &= arguments.append;
			}
		}
		if (Len(local.middle)) {
			if (Len(arguments.prependToPage) && !arguments.prependOnFirst) {
				// Strip exactly the prefix emitted for the first page in the window. That is the
				// sanitized (and possibly entity-decoded) string, or its "active " variant when the
				// first page is the current page, so its length can differ from the raw argument.
				local.firstPrefix = $paginationPrependForPage(
					args = arguments,
					sanitizedPrepend = local.sanitizedPrepend,
					isCurrentPage = (Max(1, local.currentPage - arguments.windowSize) == local.currentPage)
				);
				local.firstPrefixLen = Len(local.firstPrefix);
				if (
					local.firstPrefixLen > 0
					&& Len(local.middle) >= local.firstPrefixLen
					&& Compare(Left(local.middle, local.firstPrefixLen), local.firstPrefix) == 0
				) {
					local.middle = Mid(local.middle, local.firstPrefixLen + 1, Len(local.middle) - local.firstPrefixLen);
				}
			}
			if (Len(local.sanitizedAppend) && !arguments.appendOnLast) {
				local.middle = Mid(local.middle, 1, Len(local.middle) - Len(local.sanitizedAppend));
			}
		}
		return local.start & local.middle & local.end;
	}

	/**
	 * Internal: sets the page-number argument (a route variable or a `params`
	 * query-string entry) plus the link `text` on a copy of the `linkTo`
	 * argument struct used by `paginationLinks()`.
	 */
	public struct function $paginationLinkPageArgs(
		required struct linkToArguments,
		required struct args,
		required numeric pageNumber
	) {
		local.lta = StructCopy(arguments.linkToArguments);
		if (!arguments.args.pageNumberAsParam) {
			local.lta[arguments.args.name] = arguments.pageNumber;
		} else {
			local.lta.params = arguments.args.name & "=" & arguments.pageNumber;
			if (StructKeyExists(arguments.args, "params")) {
				local.lta.params &= "&" & arguments.args.params;
			}
		}
		local.lta.text = NumberFormat(arguments.pageNumber);
		return local.lta;
	}

	/**
	 * Internal: renders a first/last anchor for `paginationLinks()`. The
	 * surrounding `anchorDivider` is applied by the caller so first and last
	 * anchors keep their existing (opposite) divider placement.
	 */
	public string function $paginationAnchorLink(
		required struct linkToArguments,
		required struct args,
		required numeric pageNumber,
		required string sanitizedPrepend,
		required string sanitizedAppend
	) {
		local.rv = "";
		local.lta = $paginationLinkPageArgs(
			linkToArguments = arguments.linkToArguments,
			args = arguments.args,
			pageNumber = arguments.pageNumber
		);
		if (Len(arguments.args.prependToPage) && arguments.args.prependOnAnchor) {
			local.rv &= arguments.sanitizedPrepend;
		}
		local.rv &= linkTo(argumentCollection = local.lta);
		if (Len(arguments.sanitizedAppend) && arguments.args.appendOnAnchor) {
			local.rv &= arguments.sanitizedAppend;
		}
		return local.rv;
	}

	/**
	 * Internal: renders the window of numbered page links for `paginationLinks()`.
	 */
	public string function $paginationWindowMiddle(
		required struct linkToArguments,
		required struct args,
		required numeric currentPage,
		required numeric totalPages,
		required string sanitizedPrepend,
		required string sanitizedAppend
	) {
		local.middle = "";
		for (local.i = 1; local.i <= arguments.totalPages; local.i++) {
			if (
				(local.i >= (arguments.currentPage - arguments.args.windowSize) && local.i <= arguments.currentPage)
				|| (local.i <= (arguments.currentPage + arguments.args.windowSize) && local.i >= arguments.currentPage)
			) {
				local.lta = $paginationLinkPageArgs(
					linkToArguments = arguments.linkToArguments,
					args = arguments.args,
					pageNumber = local.i
				);
				if (Len(arguments.args.classForCurrent) && arguments.currentPage == local.i) {
					// apply the classForCurrent class if specified and this is the current page
					local.lta.class = arguments.args.classForCurrent;
				} else if (StructKeyExists(arguments.args, "class") && Len(arguments.args.class)) {
					// allow the class attribute to be applied to the anchor tag if specified
					local.lta.class = arguments.args.class;
				} else {
					// clear the class argument if not provided
					StructDelete(local.lta, "class");
				}
				if (Len(arguments.args.prependToPage)) {

					/*
						To fix the bug below:
						https://github.com/wheels-dev/wheels/issues/908

						We need the paginationLinks() function to set the active class to the parent of the current page item.
						The changes made here set the active class to the immediate parent of the current page element in case nested elements are passed in.
					 */

					local.middle &= $paginationPrependForPage(
						args = arguments.args,
						sanitizedPrepend = arguments.sanitizedPrepend,
						isCurrentPage = (arguments.currentPage == local.i)
					);
				}
				if (arguments.currentPage != local.i || arguments.args.linkToCurrentPage) {
					local.middle &= linkTo(argumentCollection = local.lta);
				} else {
					if (Len(arguments.args.classForCurrent)) {
						local.middle &= $element(
							name = "span",
							content = NumberFormat(local.i),
							class = arguments.args.classForCurrent,
							encode = arguments.args.encode
						);
					} else {
						local.middle &= NumberFormat(local.i);
					}
				}
				if (Len(arguments.sanitizedAppend)) {
					local.middle &= arguments.sanitizedAppend;
				}
			}
		}
		return local.middle;
	}

	/**
	 * Internal: returns the `prependToPage` string `paginationLinks()` emits before a page link,
	 * injecting "active " into the parent's class attribute for the current page when
	 * `addActiveClassToPrependedParent` is set.
	 */
	public string function $paginationPrependForPage(
		required struct args,
		required string sanitizedPrepend,
		required boolean isCurrentPage
	) {
		if (
			arguments.isCurrentPage
			&& arguments.args.addActiveClassToPrependedParent
			&& findNoCase('class', arguments.sanitizedPrepend)
		) {
			// Inject "active " into the class attribute value via regex
			if (reFindNoCase('class\s*=\s*[''"]', arguments.sanitizedPrepend)) {
				return reReplaceNoCase(arguments.sanitizedPrepend, '(class\s*=\s*[''"])', '\1active ', 'one');
			}
			return reReplaceNoCase(arguments.sanitizedPrepend, '(class\s*=\s*)', '\1active ', 'one');
		}
		return arguments.sanitizedPrepend;
	}

	/**
	 * Turns all URLs and email addresses into links.
	 *
	 * [section: View Helpers]
	 * [category: Link Functions]
	 *
	 * @text The text to create links in.
	 * @link Whether to link URLs, email addresses or both. Possible values are: `all` (default), `URLs` and `emailAddresses`.
	 * @relative Should we auto-link relative urls.
	 * @encode [see:styleSheetLinkTag].
	 */
	public string function autoLink(required string text, string link, boolean relative = true, any encode) {
		$args(name = "autoLink", args = arguments);
		local.rv = arguments.text;

		// Create anchor elements with an href attribute for all URLs found in the text.
		if (arguments.link != "emailAddresses") {
			if ($engineAdapter().isBoxLang()) {
				local.anchors = [];
				local.tempText = arguments.text;
				// Plain scan, not ReMatchNoCase over the whole text: Adobe 2023 u27
				// returns no regex match above ~64KB (#4763).
				local.anchorMatches = $findAnchorTags(local.tempText);
				for (local.i = 1; local.i <= ArrayLen(local.anchorMatches); local.i++) {
					ArrayAppend(local.anchors, local.anchorMatches[local.i]);
					local.tempText = Replace(local.tempText, local.anchorMatches[local.i], "___ANCHOR_PLACEHOLDER_" & local.i & "___", "one");
				}
				
				if (arguments.relative) {
					arguments.regex = "(?:https?://[a-zA-Z0-9][a-zA-Z0-9./_~:?##@!$&'()*+,;=%-]*|www\.[a-zA-Z0-9][a-zA-Z0-9./_~:?##@!$&'()*+,;=%-]*|/[a-zA-Z0-9][a-zA-Z0-9./_~:?##@!$&'()*+,;=%-]*)";
				} else {
					arguments.regex = "(?:https?://[a-zA-Z0-9][a-zA-Z0-9./_~:?##@!$&'()*+,;=%-]*|www\.[a-zA-Z0-9][a-zA-Z0-9./_~:?##@!$&'()*+,;=%-]*)";
				}
				local.rv = $autoLinkLoop(text = local.tempText, argumentCollection = arguments);
				
				for (local.i = 1; local.i <= ArrayLen(local.anchors); local.i++) {
					local.rv = Replace(local.rv, "___ANCHOR_PLACEHOLDER_" & local.i & "___", local.anchors[local.i], "one");
				}
			} else {
				if (arguments.relative) {
					arguments.regex = "(?:(?:<a\s[^>]+)?(?:https?://|www\.|\/)[^\s]+)";
				} else {
					arguments.regex = "(?:(?:<a\s[^>]+)?(?:https?://|www\.)[^\s]+)";
				}
				local.rv = $autoLinkLoop(text = local.rv, argumentCollection = arguments);
			}
		}

		// Create anchor elements with a "mailto:" link in an href attribute for all email addresses found in the text.
		if (arguments.link != "urls") {
			arguments.regex = "(?:(?:<a\s[^>]+)?(?:[^@\s]+)@(?:(?:[-a-z0-9]+\.)+[a-z]{2,}))";
			arguments.protocol = "mailto:";
			local.rv = $autoLinkLoop(text = local.rv, argumentCollection = arguments);
		}

		return local.rv;
	}

	/**
	 * Called from the autoLink function.
	 */
	public string function $autoLinkLoop(required string text, required string regex, string protocol = "") {
		local.startPosition = 1;
		local.match = $findAutoLinkMatch(arguments.text, arguments.regex, local.startPosition);
		while (local.match.pos[1] > 0) {
			local.startPosition = local.match.pos[1] + local.match.len[1];
			local.str = Mid(arguments.text, local.match.pos[1], local.match.len[1]);
			if (Left(local.str, 2) != "<a") {
				arguments.text = RemoveChars(arguments.text, local.match.pos[1], local.match.len[1]);
				// Trailing punctuation after the URL, with plain character checks:
				// ReMatchNoCase over the matched URL would hit the u27 regex cap on a
				// very long match too (#4763).
				local.trimmed = $autoLinkPunctuation(local.str);
				local.punctuation = local.trimmed.punctuation;
				local.str = local.trimmed.text;

				// Make sure that links beginning with "www." have a protocol.
				// Computed per match (not stored on `arguments`) so a www-form URL doesn't
				// prefix subsequent absolute URLs in the same text with "http://".
				local.protocol = arguments.protocol;
				if (Left(local.str, 4) == "www." && !Len(local.protocol)) {
					local.protocol = "http://";
				}

				arguments.href = local.protocol & local.str;
				local.element = $element(
					name = "a",
					content = local.str,
					attributes = arguments,
					skip = "text,regex,link,protocol,relative,encode",
					encode = arguments.encode
				) & local.punctuation;
				arguments.text = Insert(local.element, arguments.text, local.match.pos[1] - 1);
				local.startPosition = local.match.pos[1] + Len(local.element);
			}
			local.startPosition++;
			// BoxLang compatibility: Add bounds check to prevent IndexOutOfBoundsException
			if (local.startPosition > Len(arguments.text)) {
				break;
			}
			local.match = $findAutoLinkMatch(arguments.text, arguments.regex, local.startPosition);
		}
		return arguments.text;
	}

	/**
	 * Internal. The next regex match for autoLink, found over bounded windows of
	 * `text` rather than the whole document: Adobe CF 2023 u27 returns no match from
	 * ReFind above ~64KB (#4763). Windows are 32KB, widened once to 60KB when a
	 * match reaches the window end (a token crossing the boundary), both below the
	 * cap; consecutive windows overlap so a token near a boundary is not missed.
	 * Returns {pos: [absolutePosition], len: [length]} like ReFind's
	 * returnSubExpressions output; pos[1] is 0 when there is no match.
	 */
	public struct function $findAutoLinkMatch(required string text, required string regex, required numeric startPosition) {
		local.textLen = Len(arguments.text);
		local.start = arguments.startPosition;
		local.window = 32000;
		local.maxWindow = 60000;
		local.overlap = 1900;
		while (local.start <= local.textLen) {
			local.sliceLen = Min(local.window, local.textLen - local.start + 1);
			local.slice = Mid(arguments.text, local.start, local.sliceLen);
			local.match = ReFindNoCase(arguments.regex, local.slice, 1, true);
			if (local.match.pos[1] > 0) {
				// A match that touches the window end may continue past it: widen the
				// window once to capture the rest of the token. A single token longer
				// than ~60KB is pathological (not a real URL/email).
				local.matchEnd = local.match.pos[1] + local.match.len[1] - 1;
				if (
					local.matchEnd >= local.sliceLen
					&& local.start + local.sliceLen - 1 < local.textLen
					&& local.sliceLen < local.maxWindow
				) {
					local.sliceLen = Min(local.maxWindow, local.textLen - local.start + 1);
					local.slice = Mid(arguments.text, local.start, local.sliceLen);
					local.match = ReFindNoCase(arguments.regex, local.slice, 1, true);
				}
				return {pos: [local.start + local.match.pos[1] - 1], len: [local.match.len[1]]};
			}
			if (local.start + local.sliceLen - 1 >= local.textLen) {
				break;
			}
			local.start = local.start + local.sliceLen - local.overlap;
		}
		return {pos: [0], len: [0]};
	}

	/**
	 * Internal. Existing `<a ...>...</a>` elements in `text`, found with plain
	 * substring searches (no regex over the document). Mirrors
	 * `ReMatchNoCase("<a\s[^>]*>.*?</a>", text)` for well-formed anchors.
	 */
	public array function $findAnchorTags(required string text) {
		local.rv = [];
		local.pos = 1;
		while (local.pos <= Len(arguments.text)) {
			local.open = FindNoCase("<a", arguments.text, local.pos);
			if (!local.open) {
				break;
			}
			// Require whitespace after `<a` (the old pattern was `<a\s`).
			local.after = local.open + 2;
			if (local.after <= Len(arguments.text)) {
				local.code = Asc(Mid(arguments.text, local.after, 1));
				if (local.code != 32 && local.code != 9 && local.code != 10 && local.code != 12 && local.code != 13) {
					local.pos = local.open + 2;
					continue;
				}
			} else {
				break;
			}
			local.gt = Find(">", arguments.text, local.open);
			if (!local.gt) {
				break;
			}
			local.close = FindNoCase("</a>", arguments.text, local.gt + 1);
			if (!local.close) {
				break;
			}
			ArrayAppend(local.rv, Mid(arguments.text, local.open, local.close + 4 - local.open));
			local.pos = local.close + 4;
		}
		return local.rv;
	}

	/**
	 * Internal. Splits trailing punctuation off a matched URL: equivalent to
	 * replacing `([^\w\/-]+)$` with "" and appending the removed suffix, computed
	 * with character checks so no regex runs over the (possibly long) match.
	 * `\w` here is ASCII letters, digits and underscore, as the Java default.
	 */
	public struct function $autoLinkPunctuation(required string str) {
		local.i = Len(arguments.str);
		while (local.i >= 1) {
			local.ch = Mid(arguments.str, local.i, 1);
			local.code = Asc(local.ch);
			local.wordish = (local.code >= 48 && local.code <= 57)
				|| (local.code >= 65 && local.code <= 90)
				|| (local.code >= 97 && local.code <= 122)
				|| local.ch == "_"
				|| local.ch == "/"
				|| local.ch == "-";
			if (local.wordish) {
				break;
			}
			local.i--;
		}
		// Lucee 7 crashes on Left(str, 0), and an all-punctuation or empty match
		// drives local.i to 0 (CLAUDE.md cross-engine invariant 8).
		return {
			text = local.i > 0 ? Left(arguments.str, local.i) : "",
			punctuation = Len(arguments.str) > local.i ? Mid(arguments.str, local.i + 1, Len(arguments.str) - local.i) : ""
		};
	}

	/**
	 * Decodes HTML numeric entities (decimal &#NNN; and hex &#xHH;) to their character equivalents.
	 * Used to normalise input before regex-based XSS sanitisation so that entity-encoded
	 * payloads like &#111;nmouseover cannot bypass the pattern checks.
	 */
	public string function $decodeHtmlEntities(required string input) {
		// Plain scans: reFindNoCase/reFind over the whole input return no match above
		// ~64KB on Adobe CF 2023 u27 (#4763), which would skip entity decoding before
		// the XSS sanitising pattern checks. Two passes (hex entities, then decimal
		// entities in the result) preserve the old order.
		local.result = $decodeEntitiesByPrefix(arguments.input, true);
		local.result = $decodeEntitiesByPrefix(local.result, false);
		return local.result;
	}

	/**
	 * Internal. One $decodeHtmlEntities pass. `hex` true decodes &#xHH; entities,
	 * false decodes &#NNN; entities. Plain Find/character loops, no regex.
	 */
	public string function $decodeEntitiesByPrefix(required string input, required boolean hex) {
		local.result = arguments.input;
		local.pos = 1;
		while (local.pos <= Len(local.result)) {
			local.at = arguments.hex
				? FindNoCase("&##x", local.result, local.pos)
				: Find("&##", local.result, local.pos);
			if (!local.at) {
				break;
			}
			if (!arguments.hex && $isHexEntityStart(local.result, local.at)) {
				// Leave &#xHH; to the hex pass (the old decimal regex was &#(\d+);).
				local.pos = local.at + 1;
				continue;
			}
			local.digitStart = local.at + (arguments.hex ? 3 : 2);
			local.digitEnd = $scanEntityDigits(local.result, local.digitStart, arguments.hex);
			if (!(local.digitEnd > local.digitStart) || Mid(local.result, local.digitEnd, 1) != ";") {
				local.pos = local.at + (arguments.hex ? 3 : 2);
				continue;
			}
			local.raw = Mid(local.result, local.digitStart, local.digitEnd - local.digitStart);
			local.codePoint = $entityCodePoint($stripEntityLeadingZeros(local.raw), arguments.hex);
			if (local.codePoint < 1 || local.codePoint > 1114111) {
				local.pos = local.digitEnd + 1;
				continue;
			}
			local.char = Chr(local.codePoint);
			// Lucee 7 doesn't allow Left(str, 0); guard against match at position 1
			local.prefix = local.at > 1 ? Left(local.result, local.at - 1) : "";
			local.result = local.prefix & local.char & Mid(local.result, local.digitEnd + 1, Len(local.result));
			local.pos = local.at + Len(local.char);
		}
		return local.result;
	}

	/** Internal. True when `at` (an "&#" position) starts an &#xHH; hex entity. */
	public boolean function $isHexEntityStart(required string text, required numeric at) {
		local.digitStart = arguments.at + 2;
		if (local.digitStart > Len(arguments.text)) {
			return false;
		}
		local.c = Mid(arguments.text, local.digitStart, 1);
		return local.c == "x" || local.c == "X";
	}

	/**
	 * Internal. Position of the first character at or after `start` that is not an
	 * entity digit (hex digits for hex entities, decimal digits otherwise).
	 */
	public numeric function $scanEntityDigits(required string text, required numeric start, required boolean hex) {
		local.i = arguments.start;
		local.iEnd = Len(arguments.text);
		while (local.i <= local.iEnd) {
			local.code = Asc(Mid(arguments.text, local.i, 1));
			local.isDigit = (local.code >= 48 && local.code <= 57);
			if (!local.isDigit && arguments.hex) {
				local.isDigit = (local.code >= 65 && local.code <= 70) || (local.code >= 97 && local.code <= 102);
			}
			if (!local.isDigit) {
				break;
			}
			local.i++;
		}
		return local.i;
	}

	/** Internal. `value` without leading "0" characters (plain scan, no regex). */
	public string function $stripEntityLeadingZeros(required string value) {
		local.i = 1;
		local.iEnd = Len(arguments.value);
		while (local.i <= local.iEnd && Mid(arguments.value, local.i, 1) == "0") {
			local.i++;
		}
		return Mid(arguments.value, local.i, local.iEnd);
	}

	/** Internal. Code point for entity digits, or 0 when out of range/empty. */
	public numeric function $entityCodePoint(required string digits, required boolean hex) {
		if (!Len(arguments.digits)) {
			return 0;
		}
		if (arguments.hex) {
			return Len(arguments.digits) <= 6 ? InputBaseN(arguments.digits, 16) : 0;
		}
		return Len(arguments.digits) <= 7 ? Int(arguments.digits) : 0;
	}

	public string function $paramsToQueryString(required any params, boolean encode = true) {
		if (!isStruct(arguments.params)) {
			return arguments.params;
		}
		// Mixin copies can drop the declared default; missing means encode (S8).
		// Do not read arguments.encode unless it exists (Lucee will throw).
		local.doEncode = true;
		if (StructKeyExists(arguments, "encode") && IsBoolean(arguments.encode) && !arguments.encode) {
			local.doEncode = false;
		}
		local.queryString = "";
		for (local.key in arguments.params) {
			local.value = arguments.params[local.key];
			if (!isNull(local.value) && local.value != "") {
				// encode=true keeps the public helper's existing contract.
				// $paginationLinkToArgs passes false so URLFor encodes once (S8).
				if (local.doEncode) {
					local.queryString &= (Len(local.queryString) ? "&" : "") & encodeForUrl(local.key) & "=" & encodeForUrl(local.value);
				} else {
					local.queryString &= (Len(local.queryString) ? "&" : "") & local.key & "=" & local.value;
				}
			}
		}
		return local.queryString;
	}

}
