package com.shamtv.ads.sandbox;

import android.app.Activity;
import android.os.Bundle;
import android.graphics.Color;
import android.view.Gravity;
import android.view.View;
import android.widget.*;
import com.unity3d.ads.UnityAds;
import com.unity3d.ads.UnityAdsShowOptions;
import com.unity3d.ads.IUnityAdsInitializationListener;
import com.unity3d.ads.IUnityAdsLoadListener;
import com.unity3d.ads.IUnityAdsShowListener;
import com.unity3d.services.banners.BannerView;
import com.unity3d.services.banners.UnityBannerSize;
import com.unity3d.services.banners.BannerErrorInfo;

public class MainActivity extends Activity {
    private static final String GAME_ID = "6258487";
    private static final String INTERSTITIAL = "Interstitial_Android";
    private static final String REWARDED = "Rewarded_Android";
    private static final String BANNER = "Banner_Android";
    private TextView status;
    private LinearLayout body;
    private FrameLayout bannerFrame;
    private Button init, bannerButton, full, reward;
    private BannerView banner;
    private boolean ready, busy;
    private int rewards;

    private int dp(float n) { return (int)(getResources().getDisplayMetrics().density * n + .5f); }
    private TextView label(String s, float size, int color) {
        TextView t = new TextView(this);
        t.setText(s); t.setTextSize(size); t.setTextColor(color);
        t.setGravity(Gravity.CENTER); t.setPadding(0,dp(10),0,dp(10));
        body.addView(t,new LinearLayout.LayoutParams(-1,-2));
        return t;
    }
    private Button action(String title, Runnable callback) {
        Button b = new Button(this);
        b.setText(title); b.setAllCaps(false); b.setTextSize(17);
        LinearLayout.LayoutParams p = new LinearLayout.LayoutParams(-1,-2);
        p.setMargins(0,dp(6),0,dp(6));
        body.addView(b,p); b.setOnClickListener(v -> callback.run());
        return b;
    }
    @Override public void onCreate(Bundle b) {
        super.onCreate(b);
        getWindow().setStatusBarColor(Color.rgb(18,18,23));
        getWindow().setNavigationBarColor(Color.rgb(18,18,23));
        ScrollView scroll = new ScrollView(this);
        scroll.setFitsSystemWindows(true);
        body = new LinearLayout(this); body.setOrientation(LinearLayout.VERTICAL);
        body.setPadding(dp(18),dp(28),dp(18),dp(26));
        body.setBackgroundColor(Color.rgb(18,18,23)); body.setGravity(Gravity.CENTER_HORIZONTAL);
        scroll.addView(body); setContentView(scroll);
        label("SHAM TV • Ads Sandbox",25,0xFFF4C76D);
        label("اختبار مستقل لإعلانات Unity فقط",19,Color.WHITE);
        label("إعلانات تجريبية – لا أرباح ولا محتوى بث أو حسابات",14,0xFFBBBBBB);
        status=label("اضغط تهيئة لبدء اختبار الاتصال",16,Color.WHITE);
        init=action("تهيئة Unity Ads",this::initialize);
        bannerButton=action("تحميل / إخفاء البانر",this::toggleBanner);
        full=action("تجربة إعلان ملء الشاشة",()->loadFull(INTERSTITIAL));
        reward=action("تجربة الفيديو بمكافأة",()->loadFull(REWARDED));
        bannerFrame=new FrameLayout(this);
        body.addView(bannerFrame,new LinearLayout.LayoutParams(-1,dp(60)));
        label("Game ID: "+GAME_ID+" • Test mode ON",12,0xFF999999);
        refresh();
    }
    private void message(String text) { runOnUiThread(()->{if(!isFinishing())status.setText(text);}); }
    private void refresh() {
        init.setEnabled(!ready&&!busy);
        bannerButton.setEnabled(ready&&!busy);
        full.setEnabled(ready&&!busy); reward.setEnabled(ready&&!busy);
    }
    private void done(String s) {
        runOnUiThread(()->{if(isFinishing())return;busy=false;status.setText(s);refresh();});
    }
    private void initialize() {
        if(busy||ready)return;busy=true;refresh();message("جاري التهيئة...");
        try {
            UnityAds.initialize(getApplicationContext(),GAME_ID,true,new IUnityAdsInitializationListener(){
                @Override public void onInitializationComplete(){
                    runOnUiThread(()->{if(isFinishing())return;ready=true;done("تمت التهيئة. اختر إعلاناً تجريبياً.");});
                }
                @Override public void onInitializationFailed(UnityAds.UnityAdsInitializationError e,String m){
                    done("فشلت التهيئة: "+e+" - "+m);
                }
            });
        } catch(Exception e){done("خطأ: "+e.getMessage());}
    }
    private void loadFull(String unit) {
        if(!ready||busy)return;busy=true;refresh();message("جاري تحميل الإعلان: "+unit);
        try {
            UnityAds.load(unit,new IUnityAdsLoadListener(){
                @Override public void onUnityAdsAdLoaded(String placement){
                    runOnUiThread(()->{
                        if(isFinishing()||isDestroyed())return;
                        message("تم التحميل · جاري العرض");
                        try{
                            UnityAds.show(MainActivity.this,placement,new UnityAdsShowOptions(),new IUnityAdsShowListener(){
                                @Override public void onUnityAdsShowFailure(String p,UnityAds.UnityAdsShowError e,String m){done("فشل العرض: "+e+" - "+m);}
                                @Override public void onUnityAdsShowStart(String p){message("بدأ الإعلان التجريبي");}
                                @Override public void onUnityAdsShowClick(String p){message("تم الضغط على الإعلان التجريبي");}
                                @Override public void onUnityAdsShowComplete(String p,UnityAds.UnityAdsShowCompletionState state){
                                    runOnUiThread(()->{
                                        if(REWARDED.equals(p)&&state==UnityAds.UnityAdsShowCompletionState.COMPLETED){
                                            rewards++;done("اكتمل الفيديو • مكافآت تجريبية: "+rewards);
                                        } else done("انتهى الإعلان: "+state);
                                    });
                                }
                            });
                        }catch(Exception e){done("تعذر العرض: "+e.getMessage());}
                    });
                }
                @Override public void onUnityAdsFailedToLoad(String p,UnityAds.UnityAdsLoadError e,String m){
                    done("فشل التحميل: "+e+" - "+m);
                }
            });
        }catch(Exception e){done("تعذر التحميل: "+e.getMessage());}
    }
    private void removeBanner(){
        if(banner!=null){banner.destroy();bannerFrame.removeAllViews();banner=null;}
    }
    private void toggleBanner(){
        if(!ready||busy)return;
        if(banner!=null){removeBanner();message("تم إخفاء البانر");return;}
        busy=true;refresh();message("جاري تحميل البانر...");
        try {
            banner=new BannerView(this,BANNER,new UnityBannerSize(320,50));
            banner.setListener(new BannerView.IListener(){
                @Override public void onBannerLoaded(BannerView v){done("تم تحميل البانر التجريبي");}
                @Override public void onBannerClick(BannerView v){message("تم الضغط على البانر");}
                @Override public void onBannerFailedToLoad(BannerView v,BannerErrorInfo e){
                    runOnUiThread(()->{removeBanner();done("فشل البانر: "+e);});
                }
                @Override public void onBannerLeftApplication(BannerView v){message("تم فتح رابط الإعلان");}
                public void onBannerShown(BannerView v){message("ظهر البانر التجريبي");}
            });
            FrameLayout.LayoutParams p=new FrameLayout.LayoutParams(-2,-2,Gravity.CENTER);
            bannerFrame.addView(banner,p);
            banner.load();
        } catch(Exception e){removeBanner();done("تعذر البانر: "+e.getMessage());}
    }
    @Override protected void onDestroy(){removeBanner();super.onDestroy();}
}
