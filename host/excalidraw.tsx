// SPDX-License-Identifier: GPL-3.0-or-later

import {
	CaptureUpdateAction,
	Excalidraw,
	exportToSvg,
	loadFromBlob,
	MainMenu,
	newElementWith,
	serializeAsJSON,
} from "@excalidraw/excalidraw";
import type {
	ExcalidrawElement,
	NonDeleted,
} from "@excalidraw/excalidraw/element/types";
import type {
	AppState,
	BinaryFiles,
	ExcalidrawImperativeAPI,
} from "@excalidraw/excalidraw/types";
import {
	type PointerEvent as ReactPointerEvent,
	useCallback,
	useEffect,
	useMemo,
	useRef,
	useState,
	useSyncExternalStore,
} from "react";
import { createRoot } from "react-dom/client";
import "@excalidraw/excalidraw/index.css";
import "./excalidraw.css";
import {
	type AudienceMessage,
	drawLaser,
	elapsed,
	type LaserMessage,
	laserFade,
	type PresentKey,
	presentKey,
	type ShowMessage,
	type Stroke,
	slideBy,
	slidePoint,
	stepSlide,
} from "./present";
import {
	type Frame,
	moveSlide,
	nearestSlide,
	type Scene,
	SlideImages,
	slideFrames,
	slideName,
	slideNotes,
	type Theme,
	withNotes,
} from "./slides";

type Message = {
	type: string;
	json?: string;
	request?: number;
	name?: string;
	message?: string;
	mode?: string;
	delta?: number;
};

/** The page to Emacs while presenting: the current slide, INDEX from 0,
 * of COUNT, and its NAME. */
type SlideMessage = {
	type: "slide";
	index: number;
	count: number;
	name: string;
};

/** The page's screen: the editor, or Arrange or the console covering it. */
type Mode = "draw" | "arrange" | "present";

const rootElement = document.getElementById("root");
if (!rootElement) throw new Error("Missing editor root element");
const root = createRoot(rootElement);
const darkScheme = window.matchMedia("(prefers-color-scheme: dark)");
const prefersDarkScheme = () => darkScheme.matches;
function subscribeToColorScheme(onChange: () => void) {
	darkScheme.addEventListener("change", onChange);
	return () => darkScheme.removeEventListener("change", onChange);
}

/** The theme the console chose for the slides, which holds until the page
 * reloads; without one, they follow the system, as the editor does. */
let chosenTheme: Theme | undefined;
const themeListeners = new Set<() => void>();
const slideTheme = (): Theme =>
	chosenTheme ?? (prefersDarkScheme() ? "dark" : "light");
function subscribeToSlideTheme(onChange: () => void) {
	themeListeners.add(onChange);
	const stop = subscribeToColorScheme(onChange);
	return () => {
		themeListeners.delete(onChange);
		stop();
	};
}
function chooseSlideTheme(theme: Theme) {
	chosenTheme = theme;
	for (const listener of themeListeners) listener();
}

let api: ExcalidrawImperativeAPI | undefined;
let lastJSON = "";
let savedJSON = "";
let initialized = false;
let dirtyPending = false;
let contentKey = "";
let previousFiles: BinaryFiles | undefined;
let changeTimer: ReturnType<typeof setTimeout> | undefined;
let setStatus: (value: string) => void = () => {};
let setMode: (mode: Mode) => void = () => {};
/** The keys of the screen covering the editor, Arrange or the console,
 * while it is shown; they come before the editor's. */
let screenKeys: ((event: KeyboardEvent) => void) | undefined;
/** Set while Arrange hands a key to the editor under it. */
let forwarding = false;
const post = (message: object) => window.portalBridge?.postMessage(message);
/** Something Emacs should say, which is not a failure of the drawing. */
const notice = (message: string) => post({ type: "notice", message });

// The slide window, while presenting: a page this one opened, which shows
// the slide it is sent and sends back the presenting keys pressed there.
// Emacs shows it in its own frame, and closes it when presenting stops.
let audience: Window | null = null;
/** The slide window, once it has said it is ready. */
let readyAudience: Window | null = null;
let opens = 0;
/** The console's handlers for what the slide window says. */
let audienceReady: (() => void) | undefined;
let audienceKey: ((key: PresentKey) => void) | undefined;
/** The console's handler for Emacs's next and previous, while presenting. */
let presentDelta: ((delta: number) => void) | undefined;
window.addEventListener("message", (event) => {
	if (!audience || event.source !== audience) return;
	if (event.origin !== location.origin) return;
	const message = event.data as Partial<AudienceMessage> | null;
	if (message?.type === "ready") {
		readyAudience = audience;
		audienceReady?.();
	} else if (message?.type === "key" && typeof message.key === "string")
		audienceKey?.(message.key);
});

/** Open the slide window. Each Present has a window name of its own: a
 * page of the last one can outlive its buffer for a moment, and opening a
 * name it still has would load this one there, with no new window. */
function openAudience() {
	opens++;
	return window.open("./audience", `portal-slides-${Date.now()}-${opens}`);
}

function currentJSON() {
	if (!api || !initialized) throw new Error("The drawing is still loading");
	return serializeAsJSON(
		api.getSceneElements(),
		api.getAppState(),
		api.getFiles(),
		"local",
	);
}

function publish(json = currentJSON()) {
	clearTimeout(changeTimer);
	if (json !== lastJSON || dirtyPending) {
		dirtyPending = false;
		lastJSON = json;
		setStatus(json === savedJSON ? "Saved" : "Modified");
		post({ type: "change", json });
	}
}

function onChange(
	elements: readonly ExcalidrawElement[],
	state: AppState,
	files: BinaryFiles,
) {
	if (!initialized) return;
	// Compare only exported data. Leave potentially large base64 image payloads
	// out of this per-interaction check; Excalidraw replaces its files map when
	// adding files. Full serialization and bridge traffic are debounced below.
	const key = serializeAsJSON(elements, state, {}, "local");
	if (key === contentKey && files === previousFiles) return;
	contentKey = key;
	previousFiles = files;
	if (!dirtyPending) {
		dirtyPending = true;
		post({ type: "dirty" });
	}
	// onChange also fires for selection and viewport changes. The local serializer
	// excludes transient UI state, so those changes do not dirty the document.
	clearTimeout(changeTimer);
	changeTimer = setTimeout(
		() => publish(serializeAsJSON(elements, state, files, "local")),
		150,
	);
}

function requestSave() {
	post({ type: "save" });
}

function Editor({
	initialData,
	name,
}: {
	initialData: Awaited<ReturnType<typeof loadFromBlob>> & {
		scrollToContent: boolean;
	};
	name: string;
}) {
	const isDark = useSyncExternalStore(
		subscribeToColorScheme,
		prefersDarkScheme,
	);
	const [status, updateStatus] = useState("Saved");
	setStatus = updateStatus;
	const [mode, updateMode] = useState<Mode>("draw");
	// The slide Arrange selects and the console shows: one, so that each
	// starts where the other left off.
	const [slideId, setSlideId] = useState<string>();
	const screen = useRef(mode);
	/** Show screen NEXT. Leaving the editor starts at the slide nearest the
	 * middle of its view. Present opens the slide window first, and does not
	 * start without it; leaving Present forgets it, and Emacs closes it. */
	const show = (next: Mode) => {
		if (!api || next === screen.current) return;
		const frames = slideFrames(api.getSceneElements());
		if (next === "present") {
			if (frames.length === 0)
				return notice("This drawing has no slides: draw a frame for each");
			audience = openAudience();
			if (!audience) return notice("Portal did not open the slide window");
		} else audience = null;
		if (screen.current === "draw") {
			const view = api.getAppState();
			const zoom = view.zoom.value;
			const nearest = nearestSlide(frames, {
				x: view.width / 2 / zoom - view.scrollX,
				y: view.height / 2 / zoom - view.scrollY,
			});
			setSlideId(frames[nearest]?.id);
		}
		screen.current = next;
		updateMode(next);
		// Emacs hears of every screen shown, here rather than once React has
		// drawn it: React may draw only the last of several, and Emacs closes
		// the slide window as the page leaves Present.
		post({ type: "mode", mode: next });
	};
	setMode = show;
	const shownMode = useRef(mode);
	useEffect(() => {
		if (shownMode.current === mode) return;
		shownMode.current = mode;
		// The editor was inert under Arrange or the console, which took its focus.
		if (mode === "draw")
			document.querySelector<HTMLElement>(".excalidraw-container")?.focus();
	}, [mode]);
	const editSlide = (frame: Frame) => {
		show("draw");
		api?.scrollToContent(frame, { fitToViewport: true });
	};
	return (
		<>
			<div className="portal-editor" inert={mode !== "draw"}>
				<Excalidraw
					theme={isDark ? "dark" : "light"}
					initialData={initialData}
					name={name}
					excalidrawAPI={(value) => {
						api = value;
						// Initial data is applied after the imperative API becomes available.
						// The first onChange below establishes the normalized document baseline.
					}}
					onChange={(elements, state, files) => {
						if (state.isLoading) return;
						if (!initialized) {
							initialized = true;
							contentKey = serializeAsJSON(elements, state, {}, "local");
							previousFiles = files;
							savedJSON = lastJSON = serializeAsJSON(
								elements,
								state,
								files,
								"local",
							);
							post({ type: "loaded", json: lastJSON });
						} else onChange(elements, state, files);
					}}
					autoFocus
					validateEmbeddable={false}
					onLinkOpen={(_element, event) => event.preventDefault()}
					UIOptions={{
						canvasActions: {
							loadScene: false,
							saveToActiveFile: false,
							export: false,
							saveAsImage: false,
						},
						welcomeScreen: false,
					}}
					renderTopRightUI={() => (
						<div className="portal-save">
							<span role="status">{status}</span>
							<button type="button" onClick={requestSave}>
								Save
							</button>
						</div>
					)}
				>
					<MainMenu>
						<MainMenu.Item onSelect={requestSave}>Save drawing</MainMenu.Item>
						<MainMenu.Item onSelect={() => show("arrange")}>
							Slides
						</MainMenu.Item>
						<MainMenu.Item onSelect={() => show("present")}>
							Present
						</MainMenu.Item>
						<MainMenu.DefaultItems.ClearCanvas />
						<MainMenu.DefaultItems.ChangeCanvasBackground />
					</MainMenu>
				</Excalidraw>
			</div>
			{mode === "arrange" && api && (
				<Arrange
					editor={api}
					status={status}
					selectedId={slideId}
					onSelect={setSlideId}
					onDraw={() => show("draw")}
					onEdit={editSlide}
					onPresent={() => show("present")}
				/>
			)}
			{mode === "present" && api && (
				<Present
					editor={api}
					slideId={slideId}
					onSelect={setSlideId}
					onStop={() => show("arrange")}
				/>
			)}
		</>
	);
}

/** The scene's slides are made of, as the editor has it now, in the
 * slides' theme. */
function currentScene(editor: ExcalidrawImperativeAPI): Scene {
	return {
		elements: editor.getSceneElements(),
		files: editor.getFiles(),
		background: editor.getAppState().viewBackgroundColor,
		theme: slideTheme(),
	};
}

/** The filter Excalidraw 0.18.1's dark export puts on each embedded image,
 * the opposite of the slide's own, so that a photo keeps its colours. */
const IMAGE_INVERT_FILTER = "invert(100%) hue-rotate(180deg) saturate(1.25)";

/** WebKit has no 2D context filter. Excalidraw sets one on each dark
 * raster image's own element canvas; without it the CSS filter on the
 * whole drawing turns the image negative. Supply only that drawImage
 * operation, in this editor page, leaving its crop and transform intact. */
function supportDarkImageFilter() {
	const context = CanvasRenderingContext2D.prototype;
	if (Reflect.has(context, "filter")) return;
	const drawImage = context.drawImage;
	const bitmaps = new WeakMap<HTMLImageElement, HTMLCanvasElement>();
	context.drawImage = function (
		this: CanvasRenderingContext2D,
		...args: [CanvasImageSource, ...number[]]
	) {
		const source = args[0];
		if (
			this.filter === IMAGE_INVERT_FILTER &&
			source instanceof HTMLImageElement
		) {
			let bitmap = bitmaps.get(source);
			if (!bitmap) {
				bitmap = darkImageBitmap(source);
				bitmaps.set(source, bitmap);
			}
			args[0] = bitmap;
		}
		Reflect.apply(drawImage, this, args);
	};
}

function darkImageBitmap(image: HTMLImageElement) {
	const canvas = document.createElement("canvas");
	canvas.width = image.naturalWidth;
	canvas.height = image.naturalHeight;
	const context = canvas.getContext("2d", { willReadFrequently: true });
	if (!context) throw new Error("No 2D canvas for the drawing's image");
	context.drawImage(image, 0, 0);
	const pixels = context.getImageData(0, 0, canvas.width, canvas.height);
	const data = pixels.data;
	for (let i = 0; i < data.length; i += 4) {
		// invert(100%) then hue-rotate(180deg): reflect the luminance,
		// keeping each channel's distance from it. Clamp before saturate.
		let r = data[i] ?? 0;
		let g = data[i + 1] ?? 0;
		let b = data[i + 2] ?? 0;
		const shift = 255 - 2 * (0.213 * r + 0.715 * g + 0.072 * b);
		r = Math.max(0, Math.min(255, r + shift));
		g = Math.max(0, Math.min(255, g + shift));
		b = Math.max(0, Math.min(255, b + shift));
		const grey = 0.213 * r + 0.715 * g + 0.072 * b;
		data[i] = grey + 1.25 * (r - grey);
		data[i + 1] = grey + 1.25 * (g - grey);
		data[i + 2] = grey + 1.25 * (b - grey);
	}
	context.putImageData(pixels, 0, 0);
	return canvas;
}

supportDarkImageFilter();

/** Give the embedded images of SVG, a dark export, their colours back.
 * WebKit draws a CSS filter function in a `filter` attribute only on the
 * outer <svg>, where the slide's own goes, and ignores Excalidraw's on each
 * image; this puts the same filter there as SVG filter primitives, which it
 * draws. */
function keepImageColours(svg: SVGSVGElement) {
	const images = svg.querySelectorAll(`use[filter="${IMAGE_INVERT_FILTER}"]`);
	if (!images.length) return;
	const id = "portal-image-colours";
	const filter = new DOMParser().parseFromString(
		`<filter xmlns="http://www.w3.org/2000/svg" id="${id}"
			color-interpolation-filters="sRGB" x="0" y="0" width="1" height="1">
			<feComponentTransfer>
				<feFuncR type="linear" slope="-1" intercept="1"/>
				<feFuncG type="linear" slope="-1" intercept="1"/>
				<feFuncB type="linear" slope="-1" intercept="1"/>
			</feComponentTransfer>
			<feColorMatrix type="hueRotate" values="180"/>
			<feColorMatrix type="saturate" values="1.25"/>
		</filter>`,
		"image/svg+xml",
	).documentElement;
	(svg.querySelector("defs") ?? svg).append(
		svg.ownerDocument.importNode(filter, true),
	);
	for (const image of images) image.setAttribute("filter", `url(#${id})`);
}

/** A slide's image: the frame alone, on the scene's background, in the
 * scene's theme. Dark is Excalidraw's dark export, as the editor's dark
 * theme shows the drawing: inverted, with photos in their own colours. */
async function renderSlide(frame: Frame, scene: Scene) {
	const dark = scene.theme === "dark";
	const svg = await exportToSvg({
		elements: scene.elements.filter(
			(element): element is NonDeleted<ExcalidrawElement> => !element.isDeleted,
		),
		appState: {
			exportBackground: true,
			exportWithDarkMode: dark,
			viewBackgroundColor: scene.background,
		},
		files: scene.files,
		exportingFrame: frame,
	});
	if (dark) keepImageColours(svg);
	const text = svg.outerHTML;
	return {
		svg: text,
		url: `data:image/svg+xml;charset=utf-8,${encodeURIComponent(text)}`,
	};
}

/** A slide's image: its SVG, for the slide window, and that as a URL. */
type SlideImageData = Awaited<ReturnType<typeof renderSlide>>;

// Images last as long as the page, so a slide that did not change since
// Arrange was last shown is not drawn again.
let imagesVersion = 0;
const imageListeners = new Set<() => void>();
const failedSlides = new Set<string>();
function imagesChanged() {
	imagesVersion++;
	for (const listener of imageListeners) listener();
}
const slideImages = new SlideImages<SlideImageData>(
	renderSlide,
	(id) => {
		failedSlides.delete(id);
		imagesChanged();
	},
	(id, error) => {
		console.error(`Slide ${id}:`, error);
		failedSlides.add(id);
		imagesChanged();
	},
);
function subscribeToImages(listener: () => void) {
	imageListeners.add(listener);
	return () => imageListeners.delete(listener);
}

function SlideImage({ frame, alt }: { frame: Frame; alt: string }) {
	const image = slideImages.image(frame.id);
	// Not dragged as an image: dragging a slide moves it in the filmstrip.
	if (image) return <img src={image.url} alt={alt} draggable={false} />;
	return (
		<span className="portal-slide-pending">
			{failedSlides.has(frame.id) ? "Could not draw this slide" : ""}
		</span>
	);
}

/** What Arrange writes to a frame. */
type FrameFields = Pick<Frame, "name" | "customData">;

/** Write FIELDS to the frames they name, as one step of the editor's undo
 * history. The editor reports it as it does any change, so it reaches the
 * buffer. No frame moves on the canvas. */
function writeFrames(
	editor: ExcalidrawImperativeAPI,
	fields: ReadonlyMap<string, Partial<FrameFields>>,
) {
	if (!fields.size) return;
	editor.updateScene({
		elements: editor.getSceneElementsIncludingDeleted().map((element) => {
			const change = fields.get(element.id);
			return change ? newElementWith(element, change) : element;
		}),
		captureUpdate: CaptureUpdateAction.IMMEDIATELY,
	});
}

/** Hand EVENT, a key pressed in Arrange, to the editor under it, as if it
 * were pressed there. True when the editor used it. */
function forwardToEditor(event: KeyboardEvent) {
	const container = document.querySelector(".excalidraw-container");
	if (!container) return false;
	const copy = new KeyboardEvent("keydown", {
		key: event.key,
		code: event.code,
		metaKey: event.metaKey,
		ctrlKey: event.ctrlKey,
		altKey: event.altKey,
		shiftKey: event.shiftKey,
		bubbles: true,
		cancelable: true,
	});
	forwarding = true;
	try {
		container.dispatchEvent(copy);
	} finally {
		forwarding = false;
	}
	return copy.defaultPrevented;
}

const isField = (target: EventTarget | null) =>
	target instanceof HTMLInputElement || target instanceof HTMLTextAreaElement;

/** Notes write after this long without typing, and when the box loses the
 * keyboard. */
const NOTES_DELAY = 500;

/** A slide being dragged in the filmstrip: where it was, where it would go,
 * and whether the pointer has moved far enough to be a drag yet. */
type Drag = {
	id: string;
	pointer: number;
	startY: number;
	from: number;
	to: number;
	moving: boolean;
};

/** The editor's slides, in order, kept up to date with its scene, and the
 * one whose id is SLIDE_ID, or the first; their images are drawn now, and
 * again a moment after each change to the scene or the slides' theme.
 * SET_SCENE shows the editor's scene at once, as after an edit. */
function useDeck(editor: ExcalidrawImperativeAPI, slideId: string | undefined) {
	const [scene, setScene] = useState(() => currentScene(editor));
	const frames = useMemo(() => slideFrames(scene.elements), [scene.elements]);
	useSyncExternalStore(subscribeToImages, () => imagesVersion);
	const theme = useSyncExternalStore(subscribeToSlideTheme, slideTheme);
	useEffect(() => {
		setScene((shown) => (shown.theme === theme ? shown : { ...shown, theme }));
	}, [theme]);
	useEffect(() => {
		slideImages.update(scene);
	}, [scene]);
	useEffect(() => {
		let timer: ReturnType<typeof setTimeout> | undefined;
		const stop = editor.onChange(() => {
			clearTimeout(timer);
			timer = setTimeout(() => setScene(currentScene(editor)), 150);
		});
		return () => {
			clearTimeout(timer);
			stop();
		};
	}, [editor]);
	const found = frames.findIndex((frame) => frame.id === slideId);
	const index = found < 0 ? 0 : found;
	return { setScene, frames, index, current: frames[index], theme };
}

/** The Arrange screen: the slides in order, the selected one large, and its
 * notes. It covers the editor, which stays loaded under it. Its edits,
 * order, names and notes, are written to the frames in the editor's scene. */
function Arrange({
	editor,
	status,
	selectedId,
	onSelect,
	onDraw,
	onEdit,
	onPresent,
}: {
	editor: ExcalidrawImperativeAPI;
	status: string;
	selectedId: string | undefined;
	onSelect: (id: string) => void;
	onDraw: () => void;
	onEdit: (frame: Frame) => void;
	onPresent: () => void;
}) {
	const {
		setScene,
		frames,
		index,
		current: selected,
	} = useDeck(editor, selectedId);
	const list = useRef<HTMLDivElement>(null);

	/** Write to the frames, then show the scene at once, so that the next
	 * edit starts from this one. */
	const write = useCallback(
		(fields: ReadonlyMap<string, Partial<FrameFields>>) => {
			if (!fields.size) return;
			writeFrames(editor, fields);
			setScene(currentScene(editor));
		},
		[editor, setScene],
	);
	/** Move the slide ID to the place TO gives for where it is now. Both
	 * come from the editor's scene as it is, not from what Arrange shows,
	 * which can be a moment behind it, as after an undo. */
	const move = useCallback(
		(id: string, to: (from: number) => number) => {
			const current = slideFrames(editor.getSceneElements());
			const from = current.findIndex((frame) => frame.id === id);
			if (from < 0) return;
			write(
				new Map(
					moveSlide(current, from, to(from)).map(({ frame, order }) => [
						frame.id,
						{ customData: { ...frame.customData, slidesOrder: order } },
					]),
				),
			);
		},
		[editor, write],
	);

	// The notes being typed, until they are written.
	const [notes, setNotes] = useState<{ id: string; text: string }>();
	const notesRef = useRef(notes);
	notesRef.current = notes;
	const notesTimer = useRef<ReturnType<typeof setTimeout>>(undefined);
	const writeNotes = useCallback(() => {
		clearTimeout(notesTimer.current);
		const typed = notesRef.current;
		if (!typed) return;
		notesRef.current = undefined;
		setNotes(undefined);
		const frame = slideFrames(editor.getSceneElements()).find(
			(each) => each.id === typed.id,
		);
		if (frame && slideNotes(frame) !== typed.text)
			write(
				new Map([[frame.id, { customData: withNotes(frame, typed.text) }]]),
			);
	}, [editor, write]);
	// Notes typed for one slide are written before another is shown, and
	// before Arrange goes.
	useEffect(() => writeNotes, [writeNotes]);
	useEffect(() => {
		if (notesRef.current && notesRef.current.id !== selected?.id) writeNotes();
	}, [selected, writeNotes]);

	// A name being typed, until it is written; Escape drops it. Like notes,
	// it is written before Arrange goes, which takes the field away without
	// its losing the keyboard.
	const name = useRef<{ id: string; text: string }>(undefined);
	const [, renamed] = useState(0);
	const writeName = useCallback(() => {
		const typed = name.current;
		if (!typed) return;
		name.current = undefined;
		renamed((count) => count + 1);
		const frame = slideFrames(editor.getSceneElements()).find(
			(each) => each.id === typed.id,
		);
		const text = typed.text.trim() || null;
		if (frame && text !== frame.name)
			write(new Map([[frame.id, { name: text }]]));
	}, [editor, write]);
	useEffect(() => writeName, [writeName]);

	useEffect(() => {
		list.current?.focus();
	}, []);
	useEffect(() => {
		if (selected)
			document
				.getElementById(`portal-slide-${selected.id}`)
				?.scrollIntoView({ block: "nearest" });
	}, [selected]);

	useEffect(() => {
		screenKeys = (event) => {
			const plain =
				!event.metaKey && !event.ctrlKey && !event.altKey && !event.shiftKey;
			const option =
				event.altKey && !event.metaKey && !event.ctrlKey && !event.shiftKey;
			const undo =
				(event.metaKey || event.ctrlKey) &&
				!event.altKey &&
				event.key.toLowerCase() === "z";
			const field = isField(event.target)
				? (event.target as HTMLElement)
				: undefined;
			if (field) {
				// Fields take their keys, and an input method its own; Return in
				// a name and Escape leave them. Undo and redo are the field's:
				// WebKit leaves those keys to the app, which would give them to
				// Emacs.
				if (event.isComposing) return;
				if (undo) document.execCommand(event.shiftKey ? "redo" : "undo");
				else if (plain && event.key === "Escape") {
					if (field instanceof HTMLInputElement) {
						name.current = undefined;
						renamed((count) => count + 1);
					}
				} else if (
					!(plain && event.key === "Enter" && field instanceof HTMLInputElement)
				)
					return;
				event.preventDefault();
				if (!undo) list.current?.focus();
				return;
			}
			const step = (by: number) => {
				const next =
					frames[Math.max(0, Math.min(frames.length - 1, index + by))];
				if (next) onSelect(next.id);
			};
			if (plain && event.key === "ArrowUp") step(-1);
			else if (plain && event.key === "ArrowDown") step(1);
			else if (option && event.key === "ArrowUp" && selected)
				move(selected.id, (at) => at - 1);
			else if (option && event.key === "ArrowDown" && selected)
				move(selected.id, (at) => at + 1);
			else if (plain && event.key === "Enter" && selected) onEdit(selected);
			else if (plain && event.key === "Escape") onDraw();
			else if (undo && forwardToEditor(event)) setScene(currentScene(editor));
			else return;
			event.preventDefault();
		};
		return () => {
			screenKeys = undefined;
		};
	}, [
		editor,
		frames,
		index,
		selected,
		move,
		onSelect,
		onDraw,
		onEdit,
		setScene,
	]);

	// Dragging a slide: the pointer goes down on it and moves; where it lets
	// go, between which two slides, is where the slide goes. The handlers
	// read the drag from a ref: a page that is busy gets the pointer's
	// events back to back, with no render between them to give the handlers
	// the state the previous one set. The state draws the drop mark.
	const [drag, setDrag] = useState<Drag>();
	const current = useRef<Drag | undefined>(undefined);
	const updateDrag = (next: Drag | undefined) => {
		current.current = next;
		setDrag(next);
	};
	const dragged = useRef(false);
	const dropAt = (y: number) => {
		const options = [
			...(list.current?.querySelectorAll<HTMLElement>("[role=option]") ?? []),
		];
		const before = options.findIndex((option) => {
			const box = option.getBoundingClientRect();
			return y < box.top + box.height / 2;
		});
		return before < 0 ? options.length : before;
	};
	const onPointerDown = (event: ReactPointerEvent<HTMLDivElement>) => {
		const option = (event.target as Element).closest<HTMLElement>(
			"[role=option]",
		);
		if (event.button !== 0 || !option || isField(event.target)) return;
		const from = frames.findIndex((frame) => frame.id === option.dataset.id);
		if (from < 0) return;
		updateDrag({
			id: option.dataset.id ?? "",
			pointer: event.pointerId,
			startY: event.clientY,
			from,
			to: from,
			moving: false,
		});
	};
	const onPointerMove = (event: ReactPointerEvent<HTMLDivElement>) => {
		const drag = current.current;
		if (!drag || event.pointerId !== drag.pointer) return;
		if (!drag.moving && Math.abs(event.clientY - drag.startY) < 5) return;
		if (!drag.moving) list.current?.setPointerCapture(event.pointerId);
		// Near either end, the filmstrip scrolls.
		const box = list.current?.getBoundingClientRect();
		if (box && event.clientY < box.top + 24) list.current?.scrollBy(0, -12);
		else if (box && event.clientY > box.bottom - 24)
			list.current?.scrollBy(0, 12);
		const before = dropAt(event.clientY);
		updateDrag({
			...drag,
			moving: true,
			to: before > drag.from ? before - 1 : before,
		});
	};
	const onPointerUp = (event: ReactPointerEvent<HTMLDivElement>) => {
		const drag = current.current;
		if (!drag || event.pointerId !== drag.pointer) return;
		updateDrag(undefined);
		if (!drag.moving) return;
		// The click that ends a drag does not select.
		dragged.current = true;
		setTimeout(() => {
			dragged.current = false;
		});
		onSelect(drag.id);
		move(drag.id, () => drag.to);
	};
	const dropMark = (at: number) => {
		if (!drag?.moving || drag.to === drag.from) return undefined;
		if (at !== drag.to) return undefined;
		return drag.to > drag.from ? "after" : "before";
	};

	return (
		<div className="portal-arrange">
			<header>
				<h1>Slides</h1>
				<span className="portal-arrange-count">
					{frames.length === 1 ? "1 slide" : `${frames.length} slides`}
				</span>
				<span className="portal-arrange-status" role="status">
					{status}
				</span>
				<button type="button" onClick={onDraw}>
					Draw
				</button>
				<button type="button" onClick={onPresent} disabled={!selected}>
					Present
				</button>
			</header>
			{selected ? (
				<div className="portal-arrange-body">
					<div
						ref={list}
						className="portal-filmstrip"
						role="listbox"
						aria-label="Slides"
						aria-activedescendant={`portal-slide-${selected.id}`}
						tabIndex={0}
						onPointerDown={onPointerDown}
						onPointerMove={onPointerMove}
						onPointerUp={onPointerUp}
						onPointerCancel={() => updateDrag(undefined)}
					>
						{frames.map((frame, at) => (
							// biome-ignore lint/a11y/useKeyWithClickEvents: the list takes the keys.
							<div
								key={frame.id}
								id={`portal-slide-${frame.id}`}
								data-id={frame.id}
								data-drop={dropMark(at)}
								data-dragging={
									drag?.moving && drag.id === frame.id ? "" : undefined
								}
								role="option"
								tabIndex={-1}
								aria-selected={frame === selected}
								onClick={() => {
									if (!dragged.current) onSelect(frame.id);
								}}
								onDoubleClick={(event) => {
									if (!isField(event.target)) onEdit(frame);
								}}
							>
								<span className="portal-slide-number">{at + 1}</span>
								<span className="portal-slide-image">
									<SlideImage frame={frame} alt="" />
								</span>
								<input
									className="portal-slide-name"
									aria-label={`Name of slide ${at + 1}`}
									value={
										name.current?.id === frame.id
											? name.current.text
											: (frame.name ?? "")
									}
									placeholder={slideName(frame)}
									onFocus={() => onSelect(frame.id)}
									onChange={(event) => {
										name.current = { id: frame.id, text: event.target.value };
										renamed((count) => count + 1);
									}}
									onBlur={writeName}
								/>
							</div>
						))}
					</div>
					<main className="portal-stage">
						<div className="portal-stage-image">
							<SlideImage
								frame={selected}
								alt={`Slide ${index + 1}: ${slideName(selected)}`}
							/>
						</div>
						<section className="portal-notes">
							<label htmlFor="portal-notes-text">Notes</label>
							<textarea
								id="portal-notes-text"
								placeholder="No notes."
								value={
									notes?.id === selected.id ? notes.text : slideNotes(selected)
								}
								onChange={(event) => {
									const typed = { id: selected.id, text: event.target.value };
									notesRef.current = typed;
									setNotes(typed);
									clearTimeout(notesTimer.current);
									notesTimer.current = setTimeout(writeNotes, NOTES_DELAY);
								}}
								onBlur={writeNotes}
							/>
						</section>
					</main>
				</div>
			) : (
				<p className="portal-arrange-empty">
					This drawing has no slides. Draw a frame for each slide.
				</p>
			)}
		</div>
	);
}

/** Send the slide window IMAGE, slide INDEX of COUNT, to show. */
function showSlide(
	image: SlideImageData | undefined,
	index: number,
	count: number,
) {
	if (!audience || audience.closed || !image) return;
	const show: ShowMessage = { type: "show", svg: image.svg, index, count };
	audience.postMessage(show, location.origin);
}

/** Send the slide window the laser's lines, LASER. */
function showLaser(laser: LaserMessage) {
	if (!audience || audience.closed) return;
	audience.postMessage(laser, location.origin);
}

let strokeIds = 0;

/** The laser on the console's current slide, CURRENT, slide INDEX: a line
 * dragged there shows on the console and in the slide window, and fades
 * away once the pointer lifts. Moving to another slide drops every line.
 * The lines are the console's alone: nothing is saved or sent to Emacs.
 * Returns the props of the <svg> laid over the slide, and a function that
 * sends the slide window the lines again. */
function useLaser(current: Frame | undefined, index: number) {
	const layer = useRef<SVGSVGElement>(null);
	const strokes = useRef<Stroke[]>([]);
	const drawing = useRef<{ pointer: number; stroke: Stroke }>(undefined);
	const timers = useRef(new Set<ReturnType<typeof setTimeout>>());
	const request = useRef<number>(undefined);
	const slide = useRef({ index, width: 0, height: 0 });
	slide.current = {
		index,
		width: current?.width ?? 0,
		height: current?.height ?? 0,
	};

	const show = useCallback(() => {
		if (request.current !== undefined) cancelAnimationFrame(request.current);
		request.current = undefined;
		const laser: LaserMessage = {
			type: "laser",
			...slide.current,
			strokes: strokes.current,
		};
		if (layer.current) drawLaser(layer.current, laser);
		showLaser(laser);
	}, []);
	// While drawing, both pages are drawn again at most once a frame.
	const schedule = useCallback(() => {
		request.current ??= requestAnimationFrame(show);
	}, [show]);
	const drop = useCallback(() => {
		for (const timer of timers.current) clearTimeout(timer);
		timers.current.clear();
		strokes.current = [];
		drawing.current = undefined;
	}, []);

	const id = current?.id;
	// biome-ignore lint/correctness/useExhaustiveDependencies: a move to another slide drops every line.
	useEffect(() => {
		drop();
		show();
	}, [id, index, drop, show]);
	useEffect(
		() => () => {
			drop();
			if (request.current !== undefined) cancelAnimationFrame(request.current);
		},
		[drop],
	);

	const point = (event: ReactPointerEvent<SVGSVGElement>) => {
		const { width, height } = slide.current;
		return slidePoint(
			event.clientX,
			event.clientY,
			event.currentTarget.getBoundingClientRect(),
			width,
			height,
		);
	};
	const lift = (event: ReactPointerEvent<SVGSVGElement>) => {
		const line = drawing.current;
		if (!line || line.pointer !== event.pointerId) return;
		drawing.current = undefined;
		line.stroke.fading = true;
		const timer = setTimeout(() => {
			timers.current.delete(timer);
			strokes.current = strokes.current.filter((s) => s !== line.stroke);
			schedule();
		}, laserFade());
		timers.current.add(timer);
		schedule();
	};
	const props = {
		ref: layer,
		onPointerDown: (event: ReactPointerEvent<SVGSVGElement>) => {
			if (event.button !== 0 || drawing.current) return;
			const { point: at, inside } = point(event);
			if (!inside) return;
			event.preventDefault();
			event.currentTarget.setPointerCapture(event.pointerId);
			const stroke = { id: ++strokeIds, points: [...at], fading: false };
			strokes.current = [...strokes.current, stroke];
			drawing.current = { pointer: event.pointerId, stroke };
			schedule();
		},
		onPointerMove: (event: ReactPointerEvent<SVGSVGElement>) => {
			const line = drawing.current;
			if (!line || line.pointer !== event.pointerId) return;
			const [x, y] = point(event).point;
			const points = line.stroke.points;
			if (x === points.at(-2) && y === points.at(-1)) return;
			points.push(x, y);
			schedule();
		},
		onPointerUp: lift,
		onPointerCancel: lift,
		onLostPointerCapture: lift,
	};
	return { props, resend: show };
}

/** The time now, in milliseconds, again at each second's turn. */
function useClock() {
	const [now, setNow] = useState(() => Date.now());
	useEffect(() => {
		let timer: ReturnType<typeof setTimeout>;
		const tick = () => {
			const time = Date.now();
			setNow(time);
			timer = setTimeout(tick, 1000 - (time % 1000));
		};
		timer = setTimeout(tick, 1000 - (Date.now() % 1000));
		return () => clearTimeout(timer);
	}, []);
	return now;
}

/** The console, while presenting: the slide the slide window shows, large;
 * the next one, small; its notes; where it is in the deck; the time of day
 * and the time since presenting started; the buttons that move and stop;
 * and the one that makes the slides light or dark, for as long as the page
 * lasts. It covers the editor, as Arrange does, drives the slide window and
 * tells Emacs which slide shows. It edits nothing. */
function Present({
	editor,
	slideId,
	onSelect,
	onStop,
}: {
	editor: ExcalidrawImperativeAPI;
	slideId: string | undefined;
	onSelect: (id: string) => void;
	onStop: () => void;
}) {
	const { frames, index, current, theme } = useDeck(editor, slideId);
	const otherTheme = theme === "dark" ? "light" : "dark";
	const image = current && slideImages.image(current.id);
	const count = frames.length;
	const following = frames[index + 1];
	const name = current ? slideName(current) : "";
	const notes = current ? slideNotes(current) : "";
	const pane = useRef<HTMLDivElement>(null);
	const now = useClock();
	// Neither clock is saved: presenting again starts this one at zero.
	const [started, setStarted] = useState(() => Date.now());

	const goTo = (to: number | undefined) => {
		if (to === undefined) onStop();
		else if (frames[to]) onSelect(frames[to].id);
	};
	const act = (key: PresentKey) => goTo(stepSlide(key, index, count));
	const actions = useRef({ act, goTo, index, count });
	actions.current = { act, goTo, index, count };

	// The slide window shows the current slide once it is ready, and again
	// whenever the slide or its image changes; nothing is sent through Emacs.
	const laser = useLaser(current, index);
	const send = useRef(() => {});
	send.current = () => {
		showSlide(image, index, count);
		laser.resend();
	};
	useEffect(() => showSlide(image, index, count), [image, index, count]);
	// Emacs shows where presenting is in the mode line.
	useEffect(() => {
		if (!count) return;
		const slide: SlideMessage = { type: "slide", index, count, name };
		post(slide);
	}, [index, count, name]);
	useEffect(() => {
		audienceReady = () => send.current();
		audienceKey = (key) => actions.current.act(key);
		presentDelta = (delta) => {
			const { goTo, index, count } = actions.current;
			goTo(slideBy(index, delta, count));
		};
		screenKeys = (event) => {
			// The theme switch, the one control Tab reaches, as it has no key
			// of its own, takes Space and Return as a button does.
			const plain =
				!event.metaKey && !event.ctrlKey && !event.altKey && !event.shiftKey;
			if (
				plain &&
				(event.key === " " || event.key === "Enter") &&
				event.target instanceof HTMLButtonElement
			)
				return;
			const key = presentKey(event);
			if (!key) return;
			event.preventDefault();
			actions.current.act(key);
		};
		// The slide window may be ready before the console is shown.
		if (readyAudience && readyAudience === audience) send.current();
		pane.current?.focus();
		return () => {
			audienceReady = audienceKey = presentDelta = screenKeys = undefined;
		};
	}, []);

	return (
		<div ref={pane} className="portal-present" tabIndex={-1}>
			<header>
				<span className="portal-present-count" role="status">
					{count ? `${index + 1} / ${count}` : "No slides"}
				</span>
				<span className="portal-present-name">{name}</span>
				<span className="portal-present-clock">
					<time className="portal-present-time" title="Time of day">
						{new Date(now).toLocaleTimeString([], {
							hour: "numeric",
							minute: "2-digit",
						})}
					</time>
					<span
						className="portal-present-elapsed"
						role="timer"
						aria-label="Time presenting"
					>
						{elapsed(now - started)}
					</span>
					<button
						type="button"
						tabIndex={-1}
						title="Set the time presenting back to zero"
						onClick={() => setStarted(Date.now())}
					>
						Reset
					</button>
				</span>
			</header>
			<div className="portal-present-body">
				<main className="portal-present-stage">
					{current && (
						<div className="portal-present-slide">
							<SlideImage
								frame={current}
								alt={`Slide ${index + 1}: ${slideName(current)}`}
							/>
							<svg
								className="portal-present-laser"
								aria-hidden="true"
								{...laser.props}
							/>
						</div>
					)}
				</main>
				<aside className="portal-present-side">
					<section className="portal-present-next">
						<h2>Next</h2>
						<div className="portal-present-next-image">
							{following ? (
								<SlideImage
									frame={following}
									alt={`Slide ${index + 2}: ${slideName(following)}`}
								/>
							) : (
								<span className="portal-present-end">End</span>
							)}
						</div>
					</section>
					<section className="portal-present-notes">
						<h2>Notes</h2>
						<div className="portal-present-notes-text">
							{notes || <span className="portal-present-none">No notes.</span>}
						</div>
					</section>
				</aside>
			</div>
			<footer>
				<button
					type="button"
					tabIndex={-1}
					onClick={() => act("previous")}
					disabled={index === 0}
				>
					Previous
				</button>
				<button
					type="button"
					tabIndex={-1}
					onClick={() => act("next")}
					disabled={index >= count - 1}
				>
					Next
				</button>
				<button
					type="button"
					className="portal-present-theme"
					title={`Show the slides ${otherTheme}, whatever the system's appearance`}
					onClick={() => {
						chooseSlideTheme(otherTheme);
						// The console has the keyboard again, so Space shows the next slide.
						pane.current?.focus();
					}}
				>
					{otherTheme === "dark" ? "Dark slides" : "Light slides"}
				</button>
				<button
					type="button"
					tabIndex={-1}
					className="portal-present-stop"
					onClick={onStop}
				>
					Stop
				</button>
			</footer>
		</div>
	);
}

async function receive(message: Message) {
	try {
		if (message.type === "load") {
			if (api) throw new Error("This editor already has a document");
			const scene = await loadFromBlob(
				new Blob([message.json ?? ""]),
				null,
				null,
			);
			root.render(
				<Editor
					initialData={{ ...scene, scrollToContent: true }}
					name={message.name ?? "Drawing"}
				/>,
			);
		} else if (message.type === "snapshot") {
			// Commit an active text editor before serializing. A timeout also works
			// while the webview is hidden, where animation frames can be suspended.
			(document.activeElement as HTMLElement | null)?.blur();
			await new Promise((resolve) => setTimeout(resolve, 0));
			const json = currentJSON();
			publish(json);
			post({ type: "snapshot", request: message.request, json });
		} else if (message.type === "mode") {
			if (!api || !initialized) throw new Error("The drawing is still loading");
			if (
				message.mode !== "draw" &&
				message.mode !== "arrange" &&
				message.mode !== "present"
			)
				throw new Error(`No such screen: ${message.mode}`);
			setMode(message.mode);
		} else if (message.type === "slide") {
			// Next and previous from Emacs, while presenting.
			if (typeof message.delta !== "number" || !Number.isInteger(message.delta))
				throw new Error(`Not a number of slides: ${message.delta}`);
			if (presentDelta) presentDelta(message.delta);
			else notice("The drawing is not being presented");
		} else if (message.type === "saved") {
			savedJSON = message.json?.trim() ?? "";
			setStatus(currentJSON() === savedJSON ? "Saved" : "Modified");
		} else if (message.type === "error") {
			setStatus(message.message ?? "Save failed");
		}
	} catch (error) {
		const text = error instanceof Error ? error.message : String(error);
		if (!api)
			root.render(
				<div className="portal-error">Unable to open drawing: {text}</div>,
			);
		post({ type: "error", message: text, request: message.request });
	}
}

if (window.portalBridge) window.portalBridge.receive = receive;

// Registered before the editor mounts, so these run before its own window
// listeners. While Arrange or the console is shown, no key reaches the editor
// but the undo and redo keys Arrange hands it; a chord they leave alone is not
// prevented, so it still reaches Emacs.
window.addEventListener(
	"keydown",
	(event) => {
		if (forwarding) return;
		if ((event.metaKey || event.ctrlKey) && event.key.toLowerCase() === "s") {
			event.preventDefault();
			event.stopImmediatePropagation();
			requestSave();
		} else if (screenKeys) {
			event.stopImmediatePropagation();
			screenKeys(event);
		}
	},
	true,
);
window.addEventListener(
	"keyup",
	(event) => {
		if (screenKeys) event.stopImmediatePropagation();
	},
	true,
);
// Flush promptly before focus returns to Emacs or the editor becomes hidden.
window.addEventListener("blur", () => {
	if (initialized) publish();
});
post({ type: "ready" });
