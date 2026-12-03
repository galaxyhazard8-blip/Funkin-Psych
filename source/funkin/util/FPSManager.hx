package funkin.util;

import haxe.Timer;
import openfl.Lib;

class FPSManager
{
	public static inline final OFF:String = 'Off';
	public static inline final UNLOCKED:String = 'Unlocked';
	public static inline final DISPLAY:String = 'Display';
	public static inline final ADAPTIVE:String = 'Adaptive';
	public static final MODES:Array<String> = [OFF, UNLOCKED, DISPLAY, ADAPTIVE];

	static final STEPS:Array<Int> = [30, 48, 60, 75, 90, 120, 144, 165, 240, 360];
	static inline final MIN_FPS:Int = 30;
	static inline final UNLOCKED_LIMIT:Int = 1000;
	static inline final BACKGROUND_FPS:Int = 30;
	static inline final SAMPLE_TIME:Float = 1;

	// Turun kalau FPS < target * DROP_RATIO selama DROP_SAMPLES sampel.
	static inline final DROP_SAMPLES:Int = 2;
	static inline final DROP_RATIO:Float = 0.85;

	// Naik kalau FPS masih nahan target (>= HOLD_RATIO) DAN kerja per frame
	// cukup ringan buat step berikutnya (<= HEADROOM dari budget frame-nya).
	static inline final RAISE_SAMPLES:Int = 3;
	static inline final MAX_RAISE_SAMPLES:Int = 24;
	static inline final HOLD_RATIO:Float = 0.9;
	static inline final HEADROOM:Float = 0.8;

	// Kalau habis naik langsung turun lagi dalam QUICK_DROP_SAMPLES, tunggu lebih lama
	// sebelum coba naik lagi. Naik yang bertahan PROVEN_SAMPLES dianggap aman.
	static inline final QUICK_DROP_SAMPLES:Int = 6;
	static inline final PROVEN_SAMPLES:Int = 10;

	public static var target(default, null):Int = 60;
	public static var measuredFPS(default, null):Float = 0;
	public static var frameCost(default, null):Float = 0; // detik per frame (update + draw)

	static var initialized:Bool = false;
	static var focused:Bool = true;
	static var frames:Int = 0;
	static var sampleStart:Float = 0;
	static var lowSamples:Int = 0;
	static var highSamples:Int = 0;
	static var lastDisplayRate:Int = 0;

	static var frameStart:Float = -1;
	static var costTotal:Float = 0;
	static var sinceChange:Int = 0;
	static var lastChangeWasRaise:Bool = false;
	static var raiseNeeded:Int = RAISE_SAMPLES;
	static var settling:Bool = false;

	public static function mode():String
	{
		var value:String = Save.data.fpsRework;
		return MODES.contains(value) ? value : OFF;
	}

	public static function displayRate():Int
	{
		var rate:Int = 0;
		#if android
		var rates:Array<Float> = lime.system.MobilePerformance.supportedRefreshRates;
		if (rates.length > 0) return Std.int(Math.max(60, Math.round(rates[rates.length - 1])));
		#end
		try
		{
			var window = FlxG.stage.application.window;
			if (window != null && window.displayMode != null) rate = window.displayMode.refreshRate;
		}
		catch (e:Dynamic) {}
		return rate > 0 ? rate : 60;
	}

	public static function describe():String
	{
		return switch (mode())
		{
			case UNLOCKED: 'Unlocked';
			case DISPLAY: 'Display ($target)';
			case ADAPTIVE: 'Adaptive ($target)';
			default: '';
		}
	}

	public static function warningFPS():Float
	{
		return (mode() == UNLOCKED ? displayRate() : target) * 0.5;
	}

	public static function apply()
	{
		init();
		lastDisplayRate = displayRate();
		target = switch (mode())
		{
			case UNLOCKED: UNLOCKED_LIMIT;
			case DISPLAY, ADAPTIVE: Std.int(Math.max(MIN_FPS, lastDisplayRate));
			default: Save.data.framerate;
		}
		#if android
		switch (mode())
		{
			case UNLOCKED, DISPLAY, ADAPTIVE: lime.system.MobilePerformance.preferredRefreshRate = 1000;
			default: lime.system.MobilePerformance.matchRefreshRate(Save.data.framerate);
		}
		#end
		raiseNeeded = RAISE_SAMPLES;
		lastChangeWasRaise = false;
		sinceChange = 0;
		settling = false;
		resetSamples();
		refreshFramerate();
	}

	static function init()
	{
		if (initialized || FlxG.signals == null) return;
		initialized = true;
		FlxG.signals.preUpdate.add(onPreUpdate);
		FlxG.signals.postDraw.add(onDraw);
		FlxG.signals.postStateSwitch.add(resetSamples);
		FlxG.signals.focusLost.add(function() {
			focused = false;
			refreshFramerate();
		});
		FlxG.signals.focusGained.add(function() {
			focused = true;
			resetSamples();
			refreshFramerate();
		});
	}

	static function refreshFramerate()
	{
		var fps:Int = target;
		if (!focused && mode() != OFF) fps = Std.int(Math.min(fps, BACKGROUND_FPS));
		setFramerate(fps);
	}

	static function setFramerate(fps:Int)
	{
		if (fps > FlxG.drawFramerate)
		{
			FlxG.updateFramerate = fps;
			FlxG.drawFramerate = fps;
		}
		else
		{
			FlxG.drawFramerate = fps;
			FlxG.updateFramerate = fps;
		}
	}

	static function resetSamples()
	{
		frames = 0;
		sampleStart = Lib.getTimer();
		lowSamples = 0;
		highSamples = 0;
		costTotal = 0;
		frameStart = -1;
	}

	static function onPreUpdate()
	{
		// Ambil update pertama sejak draw terakhir, biar kerja per frame kehitung utuh.
		if (frameStart < 0) frameStart = Timer.stamp();
	}

	static function onDraw()
	{
		frames++;
		if (frameStart >= 0)
		{
			costTotal += Timer.stamp() - frameStart;
			frameStart = -1;
		}

		var now:Float = Lib.getTimer();
		var elapsed:Float = (now - sampleStart) / 1000;
		if (elapsed < SAMPLE_TIME) return;

		var hitch:Bool = elapsed > SAMPLE_TIME * 2;
		measuredFPS = frames / elapsed;
		frameCost = costTotal / frames;
		frames = 0;
		costTotal = 0;
		sampleStart = now;
		if (!focused || hitch) return;

		// Lewati 1 sampel setelah ganti target, biar angkanya nggak campur sama FPS lama.
		if (settling)
		{
			settling = false;
			return;
		}

		switch (mode())
		{
			case DISPLAY:
				if (displayRate() != lastDisplayRate) apply();
			case ADAPTIVE:
				if (displayRate() != lastDisplayRate) apply();
				else adapt();
			default:
		}
	}

	static function changeTarget(fps:Int, raised:Bool)
	{
		target = fps;
		lastChangeWasRaise = raised;
		sinceChange = 0;
		lowSamples = 0;
		highSamples = 0;
		settling = true;
		refreshFramerate();
	}

	static function adapt()
	{
		var limit:Int = Std.int(Math.max(MIN_FPS, lastDisplayRate));
		sinceChange++;
		if (lastChangeWasRaise && sinceChange == PROVEN_SAMPLES) raiseNeeded = RAISE_SAMPLES;

		// 1) Turun kalau nggak kuat nahan target.
		if (measuredFPS < target * DROP_RATIO)
		{
			highSamples = 0;
			if (++lowSamples >= DROP_SAMPLES)
			{
				lowSamples = 0;
				var lower:Int = MIN_FPS;
				for (step in STEPS)
					if (step < target && step >= measuredFPS * 0.9) { lower = step; break; }
				if (lower < target)
				{
					// Habis naik langsung gagal: kasih jeda lebih lama sebelum coba lagi.
					if (lastChangeWasRaise && sinceChange <= QUICK_DROP_SAMPLES)
						raiseNeeded = Std.int(Math.min(raiseNeeded * 2, MAX_RAISE_SAMPLES));
					changeTarget(lower, false);
				}
			}
			return;
		}
		lowSamples = 0;

		// 2) Sudah di batas layar, nggak ada yang perlu dinaikin.
		if (target >= limit)
		{
			highSamples = 0;
			return;
		}

		// 3) Naik kalau target sekarang aman DAN kerja per frame cukup ringan buat step berikutnya.
		var higher:Int = limit;
		for (step in STEPS)
			if (step > target && step <= limit) { higher = step; break; }

		var holding:Bool = measuredFPS >= target * HOLD_RATIO;
		var roomToGrow:Bool = frameCost <= (1 / higher) * HEADROOM;
		if (holding && roomToGrow)
		{
			if (++highSamples >= raiseNeeded)
				changeTarget(higher, true);
		}
		else highSamples = 0;
	}
}
