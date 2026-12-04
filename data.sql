-- ============================================================================
-- نظام إدارة شركات التوصيل والموارد البشرية - قاعدة البيانات الكاملة
-- PostgreSQL 14+  (يعمل كذلك على Supabase وأي PostgreSQL مُدار)
-- ============================================================================
-- طريقة التشغيل (على قاعدة بيانات جديدة فارغة):
--     psql -v ON_ERROR_STOP=1 -d your_database -f delivery_hr_database.sql
-- الملف يعمل داخل معاملة واحدة: إما ينجح كله أو لا يُطبَّق منه شيء.
--
-- المحتويات:
--   القسم الأول  : جداولك الأصلية بعد إصلاحها
--   القسم الثاني : الجداول المكمّلة (الشحنات، الحضور، الصلاحيات، الإشعارات، المالية، الأسطول ...)
--   القسم الثالث : العلاقات المؤجلة، الدوال، المشغّلات، البيانات الأساسية، عزل الشركات
--
-- ملاحظات للتشغيل:
--   1) الخادم يحدد المستخدم الحالي لكل طلب:
--          SELECT set_config('app.current_user_id', '<profile id>', true);
--      وعليه تعتمد دوال الصلاحيات وسجل التدقيق وعزل الشركات.
--   2) فحص الصلاحية:   SELECT has_permission('<profile id>', 'employees', 'view_salary');
--      تحميل الصلاحيات: SELECT * FROM get_user_permissions('<profile id>');
--   3) الإشعارات: كل حدث يُنشئ صفاً في notifications وصفاً لكل جهاز في
--      notification_deliveries. خدمة الإرسال (FCM / APNs / Web Push / Huawei) تسحب
--      الدفعات عبر claim_notification_deliveries() وتسجّل النتيجة عبر
--      complete_notification_delivery().
--   4) عند إضافة شركة تُنشأ تلقائياً أدوارها وصلاحياتها وحالات الشحن والترقيم.
-- ============================================================================

SET statement_timeout = 0;
SET lock_timeout = 0;
SET client_encoding = 'UTF8';
SET standard_conforming_strings = on;
SET check_function_bodies = false;
SET client_min_messages = warning;
SET row_security = off;

BEGIN;

-- ████████████████████████████████████████████████████████████████████████████
-- القسم الأول: الجداول الأصلية (بعد إصلاح الترتيب والأخطاء)
-- ████████████████████████████████████████████████████████████████████████████

-- ============================================================================
-- 📦 التوسعات المطلوبة
-- ============================================================================
CREATE EXTENSION IF NOT EXISTS "uuid-ossp";
CREATE EXTENSION IF NOT EXISTS "pgcrypto";
CREATE EXTENSION IF NOT EXISTS "btree_gist";

-- ============================================================================
-- 🔧 الدوال المساعدة
-- ============================================================================
CREATE OR REPLACE FUNCTION update_updated_at()
RETURNS trigger AS $$
BEGIN
    NEW.updated_at = now();
    RETURN NEW;
END;
$$ LANGUAGE plpgsql SET search_path = public;

-- ============================================================================
-- 🌍 الجداول المرجعية (Reference Tables)
-- ============================================================================

-- جدول الدول
CREATE TABLE public.countries (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    code character(2) UNIQUE NOT NULL,
    code3 character(3) NOT NULL,
    name_ar text NOT NULL,
    name_en text NOT NULL,
    phone_code text NOT NULL,
    continent text,
    region text,
    is_active boolean DEFAULT true,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now()
);

-- جدول اللغات
CREATE TABLE public.languages (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    code character(2) UNIQUE NOT NULL,
    name_ar text NOT NULL,
    name_en text NOT NULL,
    is_rtl boolean DEFAULT false,
    is_active boolean DEFAULT true,
    created_at timestamp with time zone DEFAULT now()
);

-- جدول العملات
CREATE TABLE public.currencies (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    code character(3) UNIQUE NOT NULL,
    name_ar text NOT NULL,
    name_en text NOT NULL,
    symbol text NOT NULL,
    symbol_native text,
    decimal_digits integer DEFAULT 2,
    rounding integer DEFAULT 0,
    exchange_rate numeric DEFAULT 1.0 CHECK (exchange_rate > 0),
    base_currency boolean DEFAULT false,
    last_updated timestamp with time zone DEFAULT now(),
    created_at timestamp with time zone DEFAULT now()
);

-- ============================================================================
-- 🏢 جدول الشركات
-- ============================================================================
CREATE TABLE public.companies (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    name text NOT NULL,
    name_en text,
    username text UNIQUE NOT NULL,
    owner_id uuid,
    phone text,
    email text,
    address text,
    logo_url text,
    country_id uuid REFERENCES public.countries(id) ON DELETE SET NULL,
    currency_id uuid REFERENCES public.currencies(id) NOT NULL,
    language_id uuid REFERENCES public.languages(id) NOT NULL,
    tax_number text,
    commercial_register text,
    website text,
    industry text,
    employee_count integer DEFAULT 0,
    status text NOT NULL DEFAULT 'active' 
        CHECK (status IN ('active', 'suspended', 'deleted', 'trial')),
    billing_plan text DEFAULT 'free'
        CHECK (billing_plan IN ('free', 'starter', 'basic', 'business', 
                                'professional', 'business_plus', 'premium', 
                                'advanced', 'corporate', 'enterprise', 'custom')),
    billing_cycle text DEFAULT 'monthly' CHECK (billing_cycle IN ('monthly', 'yearly')),
    enabled_modules jsonb DEFAULT '["hr", "attendance", "leave", "tasks"]'::jsonb,
    addon_modules jsonb DEFAULT '[]'::jsonb,
    trial_ends_at timestamp with time zone,
    subscription_expires_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now()
);

-- ============================================================================
-- 🏪 جدول الفروع
-- ============================================================================
CREATE TABLE public.branches (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    name text NOT NULL,
    name_en text,
    code text,
    location text,
    address text,
    phone text,
    email text,
    manager_id uuid,
    is_main_branch boolean DEFAULT false,
    currency_id uuid REFERENCES public.currencies(id) ON DELETE SET NULL,
    language_id uuid REFERENCES public.languages(id) ON DELETE SET NULL,
    timezone text,
    latitude numeric,
    longitude numeric,
    geofence_radius integer DEFAULT 100,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    UNIQUE(company_id, code)
);

-- ============================================================================
-- 🏛️ جدول الأقسام
-- ============================================================================
CREATE TABLE public.departments (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    branch_id uuid REFERENCES public.branches(id) ON DELETE SET NULL,
    parent_id uuid REFERENCES public.departments(id) ON DELETE CASCADE,
    name text NOT NULL,
    name_en text,
    code text NOT NULL,
    description text,
    description_en text,
    manager_id uuid,
    level integer DEFAULT 1,
    sort_order integer DEFAULT 0,
    is_active boolean DEFAULT true,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    
    UNIQUE(company_id, branch_id, code),
    CHECK (level > 0),
    CHECK (sort_order >= 0)
);

-- ============================================================================
-- 🎖️ جدول الدرجات الوظيفية
-- ============================================================================
CREATE TABLE public.grades (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    name text NOT NULL,
    name_en text,
    code text NOT NULL,
    description text,
    description_en text,
    level integer DEFAULT 1 CHECK (level > 0),
    rank integer DEFAULT 0 CHECK (rank >= 0),
    min_salary numeric DEFAULT 0 CHECK (min_salary >= 0),
    max_salary numeric DEFAULT 0 CHECK (max_salary >= 0),
    currency_id uuid REFERENCES public.currencies(id) ON DELETE SET NULL,
    is_active boolean DEFAULT true,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    
    UNIQUE(company_id, code),
    CHECK (max_salary >= min_salary)
);

-- ============================================================================
-- 👥 جدول المستخدمين (Profiles)
-- ============================================================================
CREATE TABLE public.profiles (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    user_type text NOT NULL DEFAULT 'employee'
        CHECK (user_type IN ('general_manager', 'manager', 'employee', 'merchant', 'representative')),
    name text NOT NULL,
    name_en text,
    email text NOT NULL,
    password_hash text,
    phone text,
    avatar_url text,
    branch_id uuid REFERENCES public.branches(id) ON DELETE SET NULL,
    department_id uuid REFERENCES public.departments(id) ON DELETE SET NULL,
    language_id uuid REFERENCES public.languages(id) ON DELETE SET NULL,
    manager_id uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    is_active boolean DEFAULT true,
    email_verified boolean DEFAULT false,
    phone_verified boolean DEFAULT false,
    two_factor_enabled boolean DEFAULT false,
    two_factor_secret text,
    failed_login_attempts integer DEFAULT 0,
    locked_until timestamp with time zone,
    last_login timestamp with time zone,
    last_active timestamp with time zone,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    
    UNIQUE(company_id, email),
    CHECK (failed_login_attempts >= 0)
);

-- ============================================================================
-- 👔 جدول الموظفين
-- ============================================================================
CREATE TABLE public.employees (
    id uuid PRIMARY KEY REFERENCES public.profiles(id) ON DELETE CASCADE,
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    
    -- بيانات الموظف
    name text NOT NULL,
    name_en text,
    email text,
    phone text,
    address text,
    city text,
    country_id uuid REFERENCES public.countries(id) ON DELETE SET NULL,
    date_of_birth date,
    gender text CHECK (gender IN ('male', 'female', 'other')),
    profile_picture_url text,
    avatar_url text,
    
    -- بيانات الوظيفة
    employee_code text UNIQUE,
    position text NOT NULL,
    department_id uuid REFERENCES public.departments(id) ON DELETE SET NULL,
    grade_id uuid REFERENCES public.grades(id) ON DELETE SET NULL,
    manager_id uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    branch_id uuid REFERENCES public.branches(id) ON DELETE SET NULL,
    language_id uuid REFERENCES public.languages(id) ON DELETE SET NULL,
    
    -- بيانات الراتب
    salary numeric NOT NULL CHECK (salary >= 0),
    currency_id uuid REFERENCES public.currencies(id) ON DELETE SET NULL,
    payment_frequency text NOT NULL 
        CHECK (payment_frequency IN ('daily', 'weekly', 'monthly', 'yearly')),
    
    -- بيانات التوظيف
    hire_date date NOT NULL,
    probation_end_date date,
    employment_status text DEFAULT 'active'
        CHECK (employment_status IN ('active', 'terminated', 'suspended', 'on_leave', 'probation')),
    is_remote boolean DEFAULT false,
    linked_device_id text,
    
    -- جدول العمل
    work_schedule text 
        CHECK (work_schedule IN ('full_time', 'part_time', 'morning_shift', 'evening_shift', 'no_schedule')),
    start_time time,
    end_time time,
    
    -- بيانات شخصية إضافية
    national_id text,
    passport_number text,
    marital_status text 
        CHECK (marital_status IN ('single', 'married', 'divorced', 'widowed')),
    
    -- بيانات الطوارئ
    emergency_contact text,
    emergency_phone text,
    
    -- البيانات البنكية
    bank_name text,
    iban text,
    bank_account_number text,
    
    -- التواريخ
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    
    -- القيود
    CHECK (probation_end_date IS NULL OR probation_end_date >= hire_date),
    CHECK (start_time IS NULL OR end_time IS NULL OR end_time > start_time)
);

-- ============================================================================
-- 🔗 ربط الجداول السابقة بجدول profiles
-- ============================================================================
ALTER TABLE public.companies 
ADD CONSTRAINT fk_companies_owner 
FOREIGN KEY (owner_id) REFERENCES public.profiles(id) ON DELETE SET NULL;

ALTER TABLE public.branches 
ADD CONSTRAINT fk_branches_manager 
FOREIGN KEY (manager_id) REFERENCES public.profiles(id) ON DELETE SET NULL;

ALTER TABLE public.departments 
ADD CONSTRAINT fk_departments_manager 
FOREIGN KEY (manager_id) REFERENCES public.profiles(id) ON DELETE SET NULL;

-- ============================================================================
-- 📊 الفهارس (Indexes) للأداء
-- ============================================================================

-- فهارس جدول departments
CREATE INDEX idx_departments_company_id ON public.departments(company_id);
CREATE INDEX idx_departments_branch_id ON public.departments(branch_id);
CREATE INDEX idx_departments_parent_id ON public.departments(parent_id);
CREATE INDEX idx_departments_manager_id ON public.departments(manager_id);
CREATE INDEX idx_departments_is_active ON public.departments(is_active) WHERE is_active = true;

-- فهارس جدول grades
CREATE INDEX idx_grades_company_id ON public.grades(company_id);
CREATE INDEX idx_grades_level ON public.grades(level);
CREATE INDEX idx_grades_is_active ON public.grades(is_active) WHERE is_active = true;

-- فهارس جدول profiles
CREATE INDEX idx_profiles_company_id ON public.profiles(company_id);
CREATE INDEX idx_profiles_user_type ON public.profiles(user_type);
CREATE INDEX idx_profiles_branch_id ON public.profiles(branch_id);
CREATE INDEX idx_profiles_department_id ON public.profiles(department_id);
CREATE INDEX idx_profiles_manager_id ON public.profiles(manager_id);
CREATE INDEX idx_profiles_is_active ON public.profiles(is_active) WHERE is_active = true;
CREATE INDEX idx_profiles_email ON public.profiles(email);

-- فهارس جدول employees
CREATE INDEX idx_employees_company_id ON public.employees(company_id);
CREATE INDEX idx_employees_department_id ON public.employees(department_id);
CREATE INDEX idx_employees_manager_id ON public.employees(manager_id);
CREATE INDEX idx_employees_grade_id ON public.employees(grade_id);
CREATE INDEX idx_employees_branch_id ON public.employees(branch_id);
CREATE INDEX idx_employees_employment_status ON public.employees(employment_status);
CREATE INDEX idx_employees_employee_code ON public.employees(employee_code) WHERE employee_code IS NOT NULL;
CREATE INDEX idx_employees_hire_date ON public.employees(hire_date);
CREATE INDEX idx_employees_email ON public.employees(email);
CREATE INDEX idx_employees_phone ON public.employees(phone);
CREATE INDEX idx_employees_country_id ON public.employees(country_id);

-- ============================================================================
-- 🔄 Triggers لتحديث updated_at تلقائياً
-- ============================================================================
CREATE TRIGGER trg_departments_updated_at
    BEFORE UPDATE ON public.departments
    FOR EACH ROW
    EXECUTE FUNCTION update_updated_at();

CREATE TRIGGER trg_grades_updated_at
    BEFORE UPDATE ON public.grades
    FOR EACH ROW
    EXECUTE FUNCTION update_updated_at();

CREATE TRIGGER trg_profiles_updated_at
    BEFORE UPDATE ON public.profiles
    FOR EACH ROW
    EXECUTE FUNCTION update_updated_at();

CREATE TRIGGER trg_employees_updated_at
    BEFORE UPDATE ON public.employees
    FOR EACH ROW
    EXECUTE FUNCTION update_updated_at();

CREATE TRIGGER trg_branches_updated_at
    BEFORE UPDATE ON public.branches
    FOR EACH ROW
    EXECUTE FUNCTION update_updated_at();

CREATE TRIGGER trg_countries_updated_at
    BEFORE UPDATE ON public.countries
    FOR EACH ROW
    EXECUTE FUNCTION update_updated_at();

CREATE TRIGGER trg_companies_updated_at
    BEFORE UPDATE ON public.companies
    FOR EACH ROW
    EXECUTE FUNCTION update_updated_at();

CREATE TABLE public.merchants (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    branch_id uuid REFERENCES public.branches(id) ON DELETE SET NULL,
    
    -- البيانات الأساسية
    merchant_code text NOT NULL,
    name text NOT NULL,
    name_en text,
    trade_name text,
    commercial_register text,
    tax_number text,
    
    -- بيانات الاتصال
    contact_person_name text,
    phone text NOT NULL,
    phone_2 text,
    email text,
    website text,
    
    -- الموقع الجغرافي
    country_id uuid REFERENCES public.countries(id) ON DELETE SET NULL,
    state_id uuid,  -- سيُربط لاحقاً بجدول states
    city_id uuid,   -- سيُربط لاحقاً بجدول cities
    district text,
    address text,
    address_description text,
    latitude numeric(10, 6),
    longitude numeric(10, 6),
    
    -- بيانات العمل
    business_type text CHECK (business_type IN ('retail', 'wholesale', 'restaurant', 'pharmacy', 'service', 'other')),
    industry text,
    employee_count integer DEFAULT 0 CHECK (employee_count >= 0),
    
    -- الإعدادات المالية
    credit_limit numeric DEFAULT 0 CHECK (credit_limit >= 0),
    payment_terms integer DEFAULT 0,  -- عدد الأيام
    currency_id uuid REFERENCES public.currencies(id) ON DELETE SET NULL,
    
    -- جدول الاستلام
    pickup_time_open time,
    pickup_time_close time,
    working_days jsonb DEFAULT '["mon","tue","wed","thu","fri","sat","sun"]'::jsonb,
    
    -- العمولات والمشاركة
    commission_rate numeric DEFAULT 0 CHECK (commission_rate >= 0 AND commission_rate <= 100),
    partner_share numeric(15, 2) DEFAULT 0,
    
    -- الإشعارات والخدمات
    receive_whatsapp_notifications boolean DEFAULT true,
    receive_sms_notifications boolean DEFAULT true,
    receive_email_notifications boolean DEFAULT true,
    ai_call_enabled boolean DEFAULT false,
    
    -- الحالة
    is_active boolean DEFAULT true,
    is_verified boolean DEFAULT false,
    verified_at timestamp with time zone,
    
    -- بيانات إضافية
    image_url text,
    notes text,
    
    -- التواريخ
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    
    -- القيود
    UNIQUE(company_id, merchant_code),
    CHECK (pickup_time_close IS NULL OR pickup_time_open IS NULL OR pickup_time_close > pickup_time_open)
);

-- ============================================================================
-- 📊 الفهارس (Indexes) للأداء
-- ============================================================================
CREATE INDEX idx_merchants_company_id ON public.merchants(company_id);
CREATE INDEX idx_merchants_branch_id ON public.merchants(branch_id);
CREATE INDEX idx_merchants_merchant_code ON public.merchants(merchant_code);
CREATE INDEX idx_merchants_phone ON public.merchants(phone);
CREATE INDEX idx_merchants_email ON public.merchants(email);
CREATE INDEX idx_merchants_country_id ON public.merchants(country_id);
CREATE INDEX idx_merchants_is_active ON public.merchants(is_active) WHERE is_active = true;
CREATE INDEX idx_merchants_location ON public.merchants (latitude, longitude)
    WHERE latitude IS NOT NULL AND longitude IS NOT NULL;

-- ============================================================================
-- 🔄 Trigger لتحديث updated_at تلقائياً
-- ============================================================================
CREATE TRIGGER trg_merchants_updated_at
    BEFORE UPDATE ON public.merchants
    FOR EACH ROW
    EXECUTE FUNCTION update_updated_at();

CREATE TABLE public.representatives (
    -- المفتاح الأساسي (مرتبط بـ profiles لأن المندوب هو نوع من المستخدمين)
    id uuid PRIMARY KEY REFERENCES public.profiles(id) ON DELETE CASCADE,
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    
    -- البيانات الأساسية
    representative_code text UNIQUE,
    
    -- منطقة العمل
    territory_name text NOT NULL,
    territory_description text,
    branch_id uuid REFERENCES public.branches(id) ON DELETE SET NULL,
    department_id uuid REFERENCES public.departments(id) ON DELETE SET NULL,
    
    -- الموقع الجغرافي
    country_id uuid REFERENCES public.countries(id) ON DELETE SET NULL,
    cities jsonb,  -- مصفوفة المدن التي يغطيها
    districts jsonb,  -- مصفوفة المناطق
    
    -- بيانات العمل
    vehicle_type text CHECK (vehicle_type IN ('car', 'motorcycle', 'bicycle', 'walking', 'public_transport')),
    vehicle_plate text,
    driver_license_number text,
    
    -- الأهداف والأداء
    daily_target integer DEFAULT 0 CHECK (daily_target >= 0),
    monthly_target integer DEFAULT 0 CHECK (monthly_target >= 0),
    current_month_visits integer DEFAULT 0 CHECK (current_month_visits >= 0),
    
    -- العمولات
    commission_type text CHECK (commission_type IN ('fixed', 'percentage', 'tiered')),
    commission_rate numeric DEFAULT 0 CHECK (commission_rate >= 0),
    base_salary numeric DEFAULT 0 CHECK (base_salary >= 0),
    currency_id uuid REFERENCES public.currencies(id) ON DELETE SET NULL,
    
    -- الجهاز المرتبط
    device_id uuid,  -- سيُربط لاحقاً بجدول devices
    device_token text,
    last_known_location jsonb,
    
    -- جدول العمل
    work_schedule text CHECK (work_schedule IN ('full_time', 'part_time', 'shift')),
    shift_start_time time,
    shift_end_time time,
    working_days jsonb DEFAULT '["mon","tue","wed","thu","fri","sat"]'::jsonb,
    
    -- الحالة
    is_available boolean DEFAULT true,
    is_on_duty boolean DEFAULT false,
    current_status text DEFAULT 'offline' 
        CHECK (current_status IN ('online', 'offline', 'on_visit', 'on_break', 'completed')),
    last_activity_at timestamp with time zone,
    
    -- التقييم
    rating numeric(3, 2) DEFAULT 0 CHECK (rating >= 0 AND rating <= 5),
    total_ratings integer DEFAULT 0 CHECK (total_ratings >= 0),
    
    -- البيانات البنكية
    bank_name text,
    iban text,
    bank_account_number text,
    
    -- التواريخ
    join_date date,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    
    -- القيود
    CHECK (monthly_target >= daily_target),
    CHECK (shift_end_time IS NULL OR shift_start_time IS NULL OR shift_end_time > shift_start_time)
);

-- ============================================================================
-- 📊 الفهارس (Indexes) للأداء
-- ============================================================================
CREATE INDEX idx_representatives_company_id ON public.representatives(company_id);
CREATE INDEX idx_representatives_branch_id ON public.representatives(branch_id);
CREATE INDEX idx_representatives_department_id ON public.representatives(department_id);
CREATE INDEX idx_representatives_representative_code ON public.representatives(representative_code) WHERE representative_code IS NOT NULL;
CREATE INDEX idx_representatives_is_available ON public.representatives(is_available) WHERE is_available = true;
CREATE INDEX idx_representatives_is_on_duty ON public.representatives(is_on_duty) WHERE is_on_duty = true;
CREATE INDEX idx_representatives_current_status ON public.representatives(current_status);

-- ============================================================================
-- 🔄 Trigger لتحديث updated_at تلقائياً
-- ============================================================================
CREATE TRIGGER trg_representatives_updated_at
    BEFORE UPDATE ON public.representatives
    FOR EACH ROW
    EXECUTE FUNCTION update_updated_at();

CREATE TABLE public.merchants_representatives (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    merchant_id uuid NOT NULL REFERENCES public.merchants(id) ON DELETE CASCADE,
    representative_id uuid NOT NULL REFERENCES public.representatives(id) ON DELETE CASCADE,
    
    -- نوع العلاقة
    relationship_type text DEFAULT 'primary' 
        CHECK (relationship_type IN ('primary', 'backup', 'temporary')),
    
    -- تاريخ التعيين
    assigned_at timestamp with time zone DEFAULT now(),
    assigned_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    
    -- ملاحظات
    notes text,
    
    -- الحالة
    is_active boolean DEFAULT true,
    
    -- التواريخ
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    
    -- القيود
    UNIQUE(merchant_id, representative_id)
);
-- تاجر واحد له مندوب أساسي واحد فقط
CREATE UNIQUE INDEX uq_merchants_representatives_primary
    ON public.merchants_representatives(merchant_id) WHERE relationship_type = 'primary' AND is_active;

-- ============================================================================
-- 📊 الفهارس (Indexes) للأداء
-- ============================================================================
CREATE INDEX idx_merchants_representatives_company_id ON public.merchants_representatives(company_id);
CREATE INDEX idx_merchants_representatives_merchant_id ON public.merchants_representatives(merchant_id);
CREATE INDEX idx_merchants_representatives_representative_id ON public.merchants_representatives(representative_id);
CREATE INDEX idx_merchants_representatives_is_active ON public.merchants_representatives(is_active) WHERE is_active = true;

-- ============================================================================
-- 🔄 Trigger لتحديث updated_at تلقائياً
-- ============================================================================
CREATE TRIGGER trg_merchants_representatives_updated_at
    BEFORE UPDATE ON public.merchants_representatives
    FOR EACH ROW
    EXECUTE FUNCTION update_updated_at();

CREATE TABLE public.leave_types (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    code text NOT NULL,
    name text NOT NULL,
    name_en text,
    description text,
    default_days numeric DEFAULT 0 CHECK (default_days >= 0),
    is_paid boolean DEFAULT true,
    payment_percentage numeric DEFAULT 100 CHECK (payment_percentage >= 0 AND payment_percentage <= 100),
    requires_approval boolean DEFAULT true,
    requires_attachment boolean DEFAULT false,
    max_consecutive_days integer,
    max_per_year integer,
    carry_over_allowed boolean DEFAULT false,
    max_carry_over_days numeric DEFAULT 0,
    encashment_allowed boolean DEFAULT false,
    gender text CHECK (gender IN ('male', 'female', 'all')) DEFAULT 'all',
    is_active boolean DEFAULT true,
    sort_order integer DEFAULT 0,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    
    UNIQUE(company_id, code)
);

-- ============================================================================
-- 📊 الفهارس
-- ============================================================================
CREATE INDEX idx_leave_types_company_id ON public.leave_types(company_id);
CREATE INDEX idx_leave_types_code ON public.leave_types(code);
CREATE INDEX idx_leave_types_is_active ON public.leave_types(is_active) WHERE is_active = true;

-- ============================================================================
-- 🔄 Trigger
-- ============================================================================
CREATE TRIGGER trg_leave_types_updated_at
    BEFORE UPDATE ON public.leave_types
    FOR EACH ROW
    EXECUTE FUNCTION update_updated_at();

CREATE TABLE public.holidays (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    branch_id uuid REFERENCES public.branches(id) ON DELETE CASCADE,  -- NULL = عطلة عامة لكل الفروع
    
    name text NOT NULL,
    name_en text,
    description text,
    
    -- تاريخ العطلة
    start_date date NOT NULL,
    end_date date NOT NULL,
    year integer NOT NULL,
    
    -- نوع العطلة
    holiday_type text NOT NULL CHECK (holiday_type IN (
        'public', 'religious', 'national', 'company', 'personal'
    )),
    
    -- الإعدادات
    is_paid boolean DEFAULT true,
    affects_attendance boolean DEFAULT true,  -- هل تُحسب كحضور
    affects_leave_balance boolean DEFAULT false,  -- هل تُخصم من رصيد الإجازة
    
    -- التكرار (للعطل السنوية)
    is_recurring boolean DEFAULT false,
    recurring_month integer CHECK (recurring_month >= 1 AND recurring_month <= 12),
    recurring_day integer CHECK (recurring_day >= 1 AND recurring_day <= 31),
    
    -- الحالة
    is_active boolean DEFAULT true,
    
    -- التواريخ
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    
    -- القيود
    CHECK (end_date >= start_date),
    CHECK (NOT is_recurring OR (recurring_month IS NOT NULL AND recurring_day IS NOT NULL))
);

-- ============================================================================
-- 📊 الفهارس
-- ============================================================================
CREATE INDEX idx_holidays_company_id ON public.holidays(company_id);
CREATE INDEX idx_holidays_branch_id ON public.holidays(branch_id);
CREATE INDEX idx_holidays_year ON public.holidays(year);
CREATE INDEX idx_holidays_date_range ON public.holidays(start_date, end_date);
CREATE INDEX idx_holidays_is_active ON public.holidays(is_active) WHERE is_active = true;

-- ============================================================================
-- 🔄 Trigger
-- ============================================================================
CREATE TRIGGER trg_holidays_updated_at
    BEFORE UPDATE ON public.holidays
    FOR EACH ROW
    EXECUTE FUNCTION update_updated_at();

CREATE TABLE public.leave_balances (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    employee_id uuid NOT NULL REFERENCES public.employees(id) ON DELETE CASCADE,
    leave_type_id uuid NOT NULL REFERENCES public.leave_types(id) ON DELETE CASCADE,
    year integer NOT NULL DEFAULT EXTRACT(year FROM CURRENT_DATE),
    
    -- الأرصدة
    entitlement numeric NOT NULL DEFAULT 21 CHECK (entitlement >= 0),
    carried_over numeric DEFAULT 0 CHECK (carried_over >= 0),
    additional_days numeric DEFAULT 0 CHECK (additional_days >= 0),  -- أيام إضافية ممنوحة
    total_available numeric GENERATED ALWAYS AS (entitlement + carried_over + additional_days) STORED,
    
    -- الاستخدام
    used numeric NOT NULL DEFAULT 0 CHECK (used >= 0),
    pending numeric NOT NULL DEFAULT 0 CHECK (pending >= 0),  -- طلبات قيد الموافقة
    remaining numeric GENERATED ALWAYS AS (entitlement + carried_over + additional_days - used) STORED,
    
    -- الصرف
    encashed numeric DEFAULT 0 CHECK (encashed >= 0),
    encashment_amount numeric DEFAULT 0,
    
    -- التواريخ
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    
    -- القيود
    UNIQUE(company_id, employee_id, year, leave_type_id),
    CHECK (used + pending <= entitlement + carried_over + additional_days)
);

-- ============================================================================
-- 📊 الفهارس
-- ============================================================================
CREATE INDEX idx_leave_balances_company_id ON public.leave_balances(company_id);
CREATE INDEX idx_leave_balances_employee_id ON public.leave_balances(employee_id);
CREATE INDEX idx_leave_balances_leave_type_id ON public.leave_balances(leave_type_id);
CREATE INDEX idx_leave_balances_year ON public.leave_balances(year);
CREATE INDEX idx_leave_balances_employee_year ON public.leave_balances(employee_id, year);

-- ============================================================================
-- 🔄 Trigger
-- ============================================================================
CREATE TRIGGER trg_leave_balances_updated_at
    BEFORE UPDATE ON public.leave_balances
    FOR EACH ROW
    EXECUTE FUNCTION update_updated_at();

CREATE TABLE public.leave_requests (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    employee_id uuid NOT NULL REFERENCES public.employees(id) ON DELETE CASCADE,
    leave_type_id uuid NOT NULL REFERENCES public.leave_types(id) ON DELETE RESTRICT,
    branch_id uuid REFERENCES public.branches(id) ON DELETE SET NULL,
    
    -- تفاصيل الإجازة
    start_date date NOT NULL,
    end_date date NOT NULL,
    days numeric NOT NULL CHECK (days > 0),
    hours_per_day numeric DEFAULT 8 CHECK (hours_per_day > 0),
    
    -- السبب والمستندات
    reason text NOT NULL,
    attachment_urls jsonb DEFAULT '[]'::jsonb,  -- مصفوفة روابط
    
    -- الدفع
    payment_type text NOT NULL CHECK (payment_type IN ('paid', 'half_paid', 'unpaid')),
    payment_percentage numeric DEFAULT 100 CHECK (payment_percentage >= 0 AND payment_percentage <= 100),
    salary_at_request numeric,
    deduction_amount numeric DEFAULT 0 CHECK (deduction_amount >= 0),
    
    -- الطلب
    request_date date NOT NULL DEFAULT CURRENT_DATE,
    requested_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    
    -- الحالة
    status text NOT NULL DEFAULT 'pending'
        CHECK (status IN ('pending', 'approved', 'rejected', 'cancelled', 'modified')),
    
    -- الموافقة
    approved_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    approved_at timestamp with time zone,
    approval_notes text,
    
    -- الرفض
    rejected_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    rejected_at timestamp with time zone,
    rejection_reason text,
    
    -- الإلغاء
    cancelled_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    cancelled_at timestamp with time zone,
    cancellation_reason text,
    
    -- التعديل
    modified_from_id uuid REFERENCES public.leave_requests(id) ON DELETE SET NULL,
    
    -- ملاحظات
    admin_notes text,
    employee_notes text,
    
    -- التواريخ
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    
    -- القيود
    CHECK (end_date >= start_date),
    CHECK (status != 'approved' OR approved_by IS NOT NULL),
    CHECK (status != 'rejected' OR rejected_by IS NOT NULL)
);

-- ============================================================================
-- 📊 الفهارس
-- ============================================================================
CREATE INDEX idx_leave_requests_company_id ON public.leave_requests(company_id);
CREATE INDEX idx_leave_requests_employee_id ON public.leave_requests(employee_id);
CREATE INDEX idx_leave_requests_leave_type_id ON public.leave_requests(leave_type_id);
CREATE INDEX idx_leave_requests_branch_id ON public.leave_requests(branch_id);
CREATE INDEX idx_leave_requests_status ON public.leave_requests(status);
CREATE INDEX idx_leave_requests_date_range ON public.leave_requests(start_date, end_date);
CREATE INDEX idx_leave_requests_pending ON public.leave_requests(status) WHERE status = 'pending';
CREATE INDEX idx_leave_requests_approved_by ON public.leave_requests(approved_by);

-- ============================================================================
-- 🔄 Trigger
-- ============================================================================
CREATE TRIGGER trg_leave_requests_updated_at
    BEFORE UPDATE ON public.leave_requests
    FOR EACH ROW
    EXECUTE FUNCTION update_updated_at();

CREATE TABLE public.hourly_leaves (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    employee_id uuid NOT NULL REFERENCES public.employees(id) ON DELETE CASCADE,
    leave_type_id uuid REFERENCES public.leave_types(id) ON DELETE SET NULL,
    branch_id uuid REFERENCES public.branches(id) ON DELETE SET NULL,
    
    -- الوقت
    leave_date date NOT NULL,
    start_time time NOT NULL,
    end_time time NOT NULL,
    hours numeric NOT NULL CHECK (hours > 0),
    
    -- السبب
    reason text NOT NULL,
    attachment_urls jsonb DEFAULT '[]'::jsonb,
    
    -- الطلب
    request_date date NOT NULL DEFAULT CURRENT_DATE,
    requested_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    
    -- الحالة
    status text NOT NULL DEFAULT 'pending'
        CHECK (status IN ('pending', 'approved', 'rejected', 'cancelled')),
    
    -- الموافقة
    approved_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    approved_at timestamp with time zone,
    
    -- الرفض
    rejected_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    rejected_at timestamp with time zone,
    rejection_reason text,
    
    -- الإلغاء
    cancelled_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    cancelled_at timestamp with time zone,
    cancellation_reason text,
    
    -- الدفع
    payment_type text DEFAULT 'paid' CHECK (payment_type IN ('paid', 'unpaid')),
    deduction_amount numeric DEFAULT 0 CHECK (deduction_amount >= 0),
    
    -- ملاحظات
    notes text,
    
    -- التواريخ
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    
    -- القيود
    CHECK (end_time > start_time)
);

-- ============================================================================
-- 📊 الفهارس
-- ============================================================================
CREATE INDEX idx_hourly_leaves_company_id ON public.hourly_leaves(company_id);
CREATE INDEX idx_hourly_leaves_employee_id ON public.hourly_leaves(employee_id);
CREATE INDEX idx_hourly_leaves_leave_date ON public.hourly_leaves(leave_date);
CREATE INDEX idx_hourly_leaves_status ON public.hourly_leaves(status);
CREATE INDEX idx_hourly_leaves_pending ON public.hourly_leaves(status) WHERE status = 'pending';

-- ============================================================================
-- 🔄 Trigger
-- ============================================================================
CREATE TRIGGER trg_hourly_leaves_updated_at
    BEFORE UPDATE ON public.hourly_leaves
    FOR EACH ROW
    EXECUTE FUNCTION update_updated_at();

CREATE TABLE public.advance_requests (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    employee_id uuid NOT NULL REFERENCES public.employees(id) ON DELETE CASCADE,
    branch_id uuid REFERENCES public.branches(id) ON DELETE SET NULL,
    
    -- بيانات السلفة
    amount numeric NOT NULL CHECK (amount > 0),
    currency_id uuid REFERENCES public.currencies(id) ON DELETE SET NULL,
    reason text NOT NULL,
    request_date date NOT NULL DEFAULT CURRENT_DATE,
    
    -- تفاصيل السداد
    repayment_type text NOT NULL 
        CHECK (repayment_type IN ('daily', 'weekly', 'monthly', 'yearly', 'one_time')),
    repayment_start_date date NOT NULL,
    installments_count integer NOT NULL DEFAULT 1 CHECK (installments_count > 0),
    installment_amount numeric GENERATED ALWAYS AS (amount / installments_count) STORED,
    
    -- المدفوع
    paid_installments_count integer DEFAULT 0 CHECK (paid_installments_count >= 0),
    paid_amount numeric DEFAULT 0 CHECK (paid_amount >= 0),
    remaining_amount numeric GENERATED ALWAYS AS (amount - paid_amount) STORED,
    
    -- الحالة
    status text NOT NULL DEFAULT 'pending'
        CHECK (status IN ('pending', 'approved', 'rejected', 'active', 'completed', 'cancelled')),
    
    -- الموافقة
    approved_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    approved_at timestamp with time zone,
    approval_notes text,
    
    -- الرفض
    rejected_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    rejected_at timestamp with time zone,
    rejection_reason text,
    
    -- الإلغاء
    cancelled_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    cancelled_at timestamp with time zone,
    cancellation_reason text,
    
    -- ملاحظات
    notes text,
    
    -- التواريخ
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    
    -- القيود
    CHECK (paid_amount <= amount),
    CHECK (paid_installments_count <= installments_count)
);

-- ============================================================================
-- 📊 الفهارس
-- ============================================================================
CREATE INDEX idx_advance_requests_company_id ON public.advance_requests(company_id);
CREATE INDEX idx_advance_requests_employee_id ON public.advance_requests(employee_id);
CREATE INDEX idx_advance_requests_status ON public.advance_requests(status);
CREATE INDEX idx_advance_requests_active ON public.advance_requests(status) WHERE status = 'active';
CREATE INDEX idx_advance_requests_repayment_start ON public.advance_requests(repayment_start_date);

-- ============================================================================
-- 🔄 Trigger
-- ============================================================================
CREATE TRIGGER trg_advance_requests_updated_at
    BEFORE UPDATE ON public.advance_requests
    FOR EACH ROW
    EXECUTE FUNCTION update_updated_at();

CREATE TABLE public.advance_installments (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    advance_request_id uuid NOT NULL REFERENCES public.advance_requests(id) ON DELETE CASCADE,
    employee_id uuid NOT NULL REFERENCES public.employees(id) ON DELETE CASCADE,
    
    -- تفاصيل القسط
    installment_number integer NOT NULL CHECK (installment_number > 0),
    due_date date NOT NULL,
    amount numeric NOT NULL CHECK (amount > 0),
    
    -- السداد
    paid_date date,
    paid_amount numeric DEFAULT 0 CHECK (paid_amount >= 0),
    payment_id uuid,
    
    -- الحالة
    status text NOT NULL DEFAULT 'pending'
        CHECK (status IN ('pending', 'paid', 'partial', 'overdue', 'cancelled')),
    
    -- ملاحظات
    notes text,
    
    -- التواريخ
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    
    -- القيود
    UNIQUE(advance_request_id, installment_number),
    CHECK (paid_amount <= amount)
);

-- ============================================================================
-- 📊 الفهارس
-- ============================================================================
CREATE INDEX idx_advance_installments_company_id ON public.advance_installments(company_id);
CREATE INDEX idx_advance_installments_advance_request_id ON public.advance_installments(advance_request_id);
CREATE INDEX idx_advance_installments_employee_id ON public.advance_installments(employee_id);
CREATE INDEX idx_advance_installments_due_date ON public.advance_installments(due_date);
CREATE INDEX idx_advance_installments_status ON public.advance_installments(status);
CREATE INDEX idx_advance_installments_pending ON public.advance_installments(status) WHERE status = 'pending';

-- ============================================================================
-- 🔄 Trigger
-- ============================================================================
CREATE TRIGGER trg_advance_installments_updated_at
    BEFORE UPDATE ON public.advance_installments
    FOR EACH ROW
    EXECUTE FUNCTION update_updated_at();

CREATE TABLE public.rewards (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    employee_id uuid NOT NULL REFERENCES public.employees(id) ON DELETE CASCADE,
    branch_id uuid REFERENCES public.branches(id) ON DELETE SET NULL,
    department_id uuid REFERENCES public.departments(id) ON DELETE SET NULL,
    
    -- بيانات المكافأة
    reward_type text NOT NULL CHECK (reward_type IN (
        'monetary', 'certificate', 'promotion', 'bonus', 'commission', 'gift'
    )),
    amount numeric NOT NULL CHECK (amount > 0),
    currency_id uuid REFERENCES public.currencies(id) ON DELETE SET NULL,
    
    -- السبب
    reason text NOT NULL,
    reward_date date NOT NULL,
    effective_date date NOT NULL,  -- التاريخ الذي تُطبق فيه المكافأة
    
    -- الدفع
    payment_type text DEFAULT 'one_time' 
        CHECK (payment_type IN ('one_time', 'monthly', 'quarterly', 'yearly')),
    payment_id uuid,
    
    -- الحالة
    status text DEFAULT 'pending' 
        CHECK (status IN ('pending', 'approved', 'paid', 'cancelled')),
    
    -- الموافقة
    created_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    approved_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    approved_at timestamp with time zone,
    
    -- الإلغاء
    cancelled_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    cancelled_at timestamp with time zone,
    cancellation_reason text,
    
    -- ملاحظات
    notes text,
    
    -- التواريخ
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now()
);

-- ============================================================================
-- 📊 الفهارس
-- ============================================================================
CREATE INDEX idx_rewards_company_id ON public.rewards(company_id);
CREATE INDEX idx_rewards_employee_id ON public.rewards(employee_id);
CREATE INDEX idx_rewards_branch_id ON public.rewards(branch_id);
CREATE INDEX idx_rewards_reward_date ON public.rewards(reward_date);
CREATE INDEX idx_rewards_status ON public.rewards(status);
CREATE INDEX idx_rewards_paid ON public.rewards(status) WHERE status = 'paid';

-- ============================================================================
-- 🔄 Trigger
-- ============================================================================
CREATE TRIGGER trg_rewards_updated_at
    BEFORE UPDATE ON public.rewards
    FOR EACH ROW
    EXECUTE FUNCTION update_updated_at();

CREATE TABLE public.deductions (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    employee_id uuid NOT NULL REFERENCES public.employees(id) ON DELETE CASCADE,
    branch_id uuid REFERENCES public.branches(id) ON DELETE SET NULL,
    
    -- بيانات الخصم
    deduction_type text NOT NULL CHECK (deduction_type IN (
        'absence', 'late', 'early_leave', 'penalty', 'loan', 'insurance', 'tax', 'other'
    )),
    amount numeric NOT NULL CHECK (amount > 0),
    currency_id uuid REFERENCES public.currencies(id) ON DELETE SET NULL,
    
    -- السبب
    reason text NOT NULL,
    deduction_date date NOT NULL,
    effective_date date NOT NULL,
    
    -- المرجع (ربط بالسبب)
    reference_type text CHECK (reference_type IN ('absence', 'late', 'hourly_leave', 'advance', 'penalty')),
    reference_id uuid,
    
    -- الدفع
    payment_type text DEFAULT 'one_time' 
        CHECK (payment_type IN ('one_time', 'installment')),
    installments_count integer DEFAULT 1 CHECK (installments_count > 0),
    payment_id uuid,
    
    -- الحالة
    status text DEFAULT 'pending' 
        CHECK (status IN ('pending', 'approved', 'paid', 'cancelled')),
    
    -- الموافقة
    created_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    approved_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    approved_at timestamp with time zone,
    
    -- الإلغاء
    cancelled_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    cancelled_at timestamp with time zone,
    cancellation_reason text,
    
    -- ملاحظات
    notes text,
    
    -- التواريخ
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now()
);

-- ============================================================================
-- 📊 الفهارس
-- ============================================================================
CREATE INDEX idx_deductions_company_id ON public.deductions(company_id);
CREATE INDEX idx_deductions_employee_id ON public.deductions(employee_id);
CREATE INDEX idx_deductions_branch_id ON public.deductions(branch_id);
CREATE INDEX idx_deductions_deduction_date ON public.deductions(deduction_date);
CREATE INDEX idx_deductions_type ON public.deductions(deduction_type);
CREATE INDEX idx_deductions_status ON public.deductions(status);

-- ============================================================================
-- 🔄 Trigger
-- ============================================================================
CREATE TRIGGER trg_deductions_updated_at
    BEFORE UPDATE ON public.deductions
    FOR EACH ROW
    EXECUTE FUNCTION update_updated_at();

CREATE TABLE public.absences (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    employee_id uuid NOT NULL REFERENCES public.employees(id) ON DELETE CASCADE,
    branch_id uuid REFERENCES public.branches(id) ON DELETE SET NULL,
    department_id uuid REFERENCES public.departments(id) ON DELETE SET NULL,
    
    -- التاريخ
    date date NOT NULL,
    day_of_week integer GENERATED ALWAYS AS (EXTRACT(DOW FROM date)::integer) STORED,
    
    -- السبب
    reason text,
    absence_type text DEFAULT 'unpaid' 
        CHECK (absence_type IN ('paid', 'unpaid', 'half_paid', 'sick', 'emergency')),
    
    -- الخصم
    deduction_amount numeric DEFAULT 0 CHECK (deduction_amount >= 0),
    deduction_id uuid REFERENCES public.deductions(id) ON DELETE SET NULL,
    
    -- الحالة
    status text DEFAULT 'active' CHECK (status IN ('active', 'paid', 'cancelled', 'justified')),
    
    -- التسجيل
    created_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    recorded_at timestamp with time zone DEFAULT now(),
    
    -- المبررات
    justification text,
    attachment_urls jsonb DEFAULT '[]'::jsonb,
    justified_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    justified_at timestamp with time zone,
    
    -- الدفع
    payment_id uuid,
    
    -- ملاحظات
    notes text,
    
    -- التواريخ
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    
    -- القيود
    UNIQUE(company_id, employee_id, date)
);

-- ============================================================================
-- 📊 الفهارس
-- ============================================================================
CREATE INDEX idx_absences_company_id ON public.absences(company_id);
CREATE INDEX idx_absences_employee_id ON public.absences(employee_id);
CREATE INDEX idx_absences_branch_id ON public.absences(branch_id);
CREATE INDEX idx_absences_date ON public.absences(date);
CREATE INDEX idx_absences_status ON public.absences(status);
CREATE INDEX idx_absences_unpaid ON public.absences(absence_type) WHERE absence_type = 'unpaid';

-- ============================================================================
-- 🔄 Trigger
-- ============================================================================
CREATE TRIGGER trg_absences_updated_at
    BEFORE UPDATE ON public.absences
    FOR EACH ROW
    EXECUTE FUNCTION update_updated_at();

CREATE TABLE public.expenses (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    branch_id uuid REFERENCES public.branches(id) ON DELETE SET NULL,
    department_id uuid REFERENCES public.departments(id) ON DELETE SET NULL,
    
    -- بيانات المصروف
    expense_type text NOT NULL CHECK (expense_type IN (
        'travel', 'food', 'accommodation', 'transportation', 'supplies', 
        'equipment', 'maintenance', 'marketing', 'utilities', 'other'
    )),
    description text NOT NULL,
    amount numeric NOT NULL CHECK (amount > 0),
    currency_id uuid REFERENCES public.currencies(id) ON DELETE SET NULL,
    exchange_rate numeric DEFAULT 1.0 CHECK (exchange_rate > 0),
    amount_in_base_currency numeric GENERATED ALWAYS AS (amount * exchange_rate) STORED,
    
    -- المستندات
    receipt_urls jsonb DEFAULT '[]'::jsonb,
    invoice_number text,
    
    -- الطالب
    requested_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    request_date date NOT NULL DEFAULT CURRENT_DATE,
    
    -- الموافقة
    status text DEFAULT 'pending' 
        CHECK (status IN ('pending', 'approved', 'rejected', 'paid', 'cancelled')),
    approved_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    approved_at timestamp with time zone,
    
    -- الدفع
    paid_to uuid REFERENCES public.profiles(id) ON DELETE SET NULL,  -- الموظف المستلم
    payment_method text CHECK (payment_method IN ('cash', 'bank_transfer', 'credit_card', 'check')),
    payment_date date,
    payment_reference text,
    
    -- الرفض
    rejected_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    rejected_at timestamp with time zone,
    rejection_reason text,
    
    -- الإلغاء
    cancelled_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    cancelled_at timestamp with time zone,
    cancellation_reason text,
    
    -- ملاحظات
    notes text,
    
    -- التواريخ
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now()
);

-- ============================================================================
-- 📊 الفهارس
-- ============================================================================
CREATE INDEX idx_expenses_company_id ON public.expenses(company_id);
CREATE INDEX idx_expenses_branch_id ON public.expenses(branch_id);
CREATE INDEX idx_expenses_department_id ON public.expenses(department_id);
CREATE INDEX idx_expenses_requested_by ON public.expenses(requested_by);
CREATE INDEX idx_expenses_request_date ON public.expenses(request_date);
CREATE INDEX idx_expenses_status ON public.expenses(status);
CREATE INDEX idx_expenses_pending ON public.expenses(status) WHERE status = 'pending';

-- ============================================================================
-- 🔄 Trigger
-- ============================================================================
CREATE TRIGGER trg_expenses_updated_at
    BEFORE UPDATE ON public.expenses
    FOR EACH ROW
    EXECUTE FUNCTION update_updated_at();

CREATE TABLE public.salary_payments (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    employee_id uuid NOT NULL REFERENCES public.employees(id) ON DELETE CASCADE,
    branch_id uuid REFERENCES public.branches(id) ON DELETE SET NULL,
    payroll_run_id uuid,  -- سيُربط لاحقاً بجدول payroll_runs
    
    -- فترة الدفع
    payment_frequency text NOT NULL 
        CHECK (payment_frequency IN ('daily', 'weekly', 'monthly', 'yearly')),
    period_year integer NOT NULL,
    period_month integer CHECK (period_month >= 1 AND period_month <= 12),
    period_week integer CHECK (period_week >= 1 AND period_week <= 53),
    period_start date NOT NULL,
    period_end date NOT NULL,
    
    -- العملة
    currency_id uuid REFERENCES public.currencies(id) ON DELETE SET NULL,
    exchange_rate numeric DEFAULT 1.0 CHECK (exchange_rate > 0),
    
    -- الراتب الأساسي
    base_salary numeric NOT NULL CHECK (base_salary >= 0),
    
    -- أيام العمل
    total_working_days integer DEFAULT 0 CHECK (total_working_days >= 0),
    actual_working_days integer DEFAULT 0 CHECK (actual_working_days >= 0),
    
    -- الإجازات والغيابات
    paid_leave_days numeric DEFAULT 0 CHECK (paid_leave_days >= 0),
    unpaid_leave_days numeric DEFAULT 0 CHECK (unpaid_leave_days >= 0),
    half_paid_leave_days numeric DEFAULT 0 CHECK (half_paid_leave_days >= 0),
    absence_days numeric DEFAULT 0 CHECK (absence_days >= 0),
    
    -- الإجازات بالساعات
    hourly_leave_hours numeric DEFAULT 0 CHECK (hourly_leave_hours >= 0),
    hourly_leave_deduction numeric DEFAULT 0 CHECK (hourly_leave_deduction >= 0),
    
    -- التأخير
    late_minutes integer DEFAULT 0 CHECK (late_minutes >= 0),
    late_deduction numeric DEFAULT 0 CHECK (late_deduction >= 0),
    
    -- العمل الإضافي
    overtime_hours numeric DEFAULT 0 CHECK (overtime_hours >= 0),
    overtime_amount numeric DEFAULT 0 CHECK (overtime_amount >= 0),
    
    -- السلف والأقساط
    advances_amount numeric DEFAULT 0 CHECK (advances_amount >= 0),
    advance_installments_amount numeric DEFAULT 0 CHECK (advance_installments_amount >= 0),
    
    -- الخصومات والمكافآت
    deductions_amount numeric DEFAULT 0 CHECK (deductions_amount >= 0),
    rewards_amount numeric DEFAULT 0 CHECK (rewards_amount >= 0),
    
    -- البدلات
    allowances_amount numeric DEFAULT 0 CHECK (allowances_amount >= 0),
    
    -- الضرائب والتأمينات
    tax_amount numeric DEFAULT 0 CHECK (tax_amount >= 0),
    insurance_amount numeric DEFAULT 0 CHECK (insurance_amount >= 0),
    
    -- الحسابات النهائية
    gross_salary numeric GENERATED ALWAYS AS (base_salary + overtime_amount + rewards_amount + allowances_amount) STORED,
    total_deductions numeric GENERATED ALWAYS AS (
        deductions_amount + advances_amount + advance_installments_amount +
        hourly_leave_deduction + late_deduction + tax_amount + insurance_amount +
        COALESCE(base_salary / NULLIF(total_working_days, 0), 0)
            * (unpaid_leave_days + absence_days + half_paid_leave_days * 0.5)
    ) STORED,
    net_salary numeric GENERATED ALWAYS AS (
        (base_salary + overtime_amount + rewards_amount + allowances_amount)
        - (deductions_amount + advances_amount + advance_installments_amount +
        hourly_leave_deduction + late_deduction + tax_amount + insurance_amount +
        COALESCE(base_salary / NULLIF(total_working_days, 0), 0)
            * (unpaid_leave_days + absence_days + half_paid_leave_days * 0.5))
    ) STORED,
    
    -- الدفع
    payment_date date NOT NULL,
    payment_method text CHECK (payment_method IN (
        'cash', 'bank_transfer', 'credit_card', 'debit_card', 'check', 'online_payment'
    )),
    reference_number text,
    
    -- المستندات
    receipt_url text,
    payslip_url text,
    
    -- التسجيل
    paid_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    paid_at timestamp with time zone DEFAULT now(),
    
    -- الحالة
    status text DEFAULT 'pending' 
        CHECK (status IN ('pending', 'approved', 'paid', 'cancelled')),
    
    -- ملاحظات
    notes text,
    
    -- التواريخ
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    
    -- القيود
    CHECK (actual_working_days <= total_working_days),
    CHECK (net_salary >= 0)
);

-- ============================================================================
-- 📊 الفهارس
-- ============================================================================
CREATE INDEX idx_salary_payments_company_id ON public.salary_payments(company_id);
CREATE INDEX idx_salary_payments_employee_id ON public.salary_payments(employee_id);
CREATE INDEX idx_salary_payments_branch_id ON public.salary_payments(branch_id);
CREATE INDEX idx_salary_payments_period ON public.salary_payments(period_year, period_month);
CREATE INDEX idx_salary_payments_payment_date ON public.salary_payments(payment_date);
CREATE INDEX idx_salary_payments_status ON public.salary_payments(status);
CREATE INDEX idx_salary_payments_paid ON public.salary_payments(status) WHERE status = 'paid';
CREATE INDEX idx_salary_payments_employee_period ON public.salary_payments(employee_id, period_year DESC, period_month DESC);

-- ============================================================================
-- 🔄 Trigger
-- ============================================================================
CREATE TRIGGER trg_salary_payments_updated_at
    BEFORE UPDATE ON public.salary_payments
    FOR EACH ROW
    EXECUTE FUNCTION update_updated_at();

CREATE TABLE public.overtime_requests (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    employee_id uuid NOT NULL REFERENCES public.employees(id) ON DELETE CASCADE,
    branch_id uuid REFERENCES public.branches(id) ON DELETE SET NULL,
    department_id uuid REFERENCES public.departments(id) ON DELETE SET NULL,
    
    -- الوقت
    date date NOT NULL,
    start_time time NOT NULL,
    end_time time NOT NULL,
    hours numeric NOT NULL CHECK (hours > 0),
    
    -- السبب
    reason text NOT NULL,
    project_name text,
    
    -- الطلب
    request_date date NOT NULL DEFAULT CURRENT_DATE,
    requested_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    
    -- الحساب
    hourly_rate numeric CHECK (hourly_rate >= 0),
    multiplier numeric DEFAULT 1.5 CHECK (multiplier >= 1),
    amount numeric GENERATED ALWAYS AS (hours * hourly_rate * multiplier) STORED,
    
    -- الحالة
    status text NOT NULL DEFAULT 'pending'
        CHECK (status IN ('pending', 'approved', 'rejected', 'paid', 'cancelled')),
    
    -- الموافقة
    approved_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    approved_at timestamp with time zone,
    approval_notes text,
    
    -- الدفع
    payment_id uuid REFERENCES public.salary_payments(id) ON DELETE SET NULL,
    paid_at timestamp with time zone,
    amount_paid numeric DEFAULT 0 CHECK (amount_paid >= 0),
    
    -- الرفض
    rejected_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    rejected_at timestamp with time zone,
    rejection_reason text,
    
    -- الإلغاء
    cancelled_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    cancelled_at timestamp with time zone,
    cancellation_reason text,
    
    -- ملاحظات
    notes text,
    
    -- التواريخ
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    
    -- القيود
    CHECK (end_time > start_time),
    CHECK (status != 'paid' OR payment_id IS NOT NULL)
);

-- ============================================================================
-- 📊 الفهارس
-- ============================================================================
CREATE INDEX idx_overtime_requests_company_id ON public.overtime_requests(company_id);
CREATE INDEX idx_overtime_requests_employee_id ON public.overtime_requests(employee_id);
CREATE INDEX idx_overtime_requests_date ON public.overtime_requests(date);
CREATE INDEX idx_overtime_requests_status ON public.overtime_requests(status);
CREATE INDEX idx_overtime_requests_pending ON public.overtime_requests(status) WHERE status = 'pending';

-- ============================================================================
-- 🔄 Trigger
-- ============================================================================
CREATE TRIGGER trg_overtime_requests_updated_at
    BEFORE UPDATE ON public.overtime_requests
    FOR EACH ROW
    EXECUTE FUNCTION update_updated_at();

CREATE TABLE public.payroll_runs (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    
    -- بيانات الدورة
    name text NOT NULL,
    payment_frequency text NOT NULL 
        CHECK (payment_frequency IN ('daily', 'weekly', 'monthly', 'yearly')),
    period_year integer NOT NULL,
    period_month integer CHECK (period_month >= 1 AND period_month <= 12),
    period_week integer CHECK (period_week >= 1 AND period_week <= 53),
    period_start date NOT NULL,
    period_end date NOT NULL,
    
    -- التنفيذ
    started_at timestamp with time zone,
    completed_at timestamp with time zone,
    started_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    completed_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    
    -- الإحصائيات
    total_employees integer DEFAULT 0,
    total_salary numeric DEFAULT 0,
    total_deductions numeric DEFAULT 0,
    total_net_salary numeric DEFAULT 0,
    
    -- الحالة
    status text DEFAULT 'draft'
        CHECK (status IN ('draft', 'processing', 'completed', 'cancelled')),
    
    -- ملاحظات
    notes text,
    
    -- التواريخ
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now()
);

-- ============================================================================
-- 📊 الفهارس
-- ============================================================================
CREATE INDEX idx_payroll_runs_company_id ON public.payroll_runs(company_id);
CREATE INDEX idx_payroll_runs_period ON public.payroll_runs(period_year, period_month);
CREATE INDEX idx_payroll_runs_status ON public.payroll_runs(status);

-- ============================================================================
-- 🔄 Trigger
-- ============================================================================
CREATE TRIGGER trg_payroll_runs_updated_at
    BEFORE UPDATE ON public.payroll_runs
    FOR EACH ROW
    EXECUTE FUNCTION update_updated_at();

-- إضافة FK إلى salary_payments
ALTER TABLE public.salary_payments 
ADD CONSTRAINT fk_salary_payments_payroll_run 
FOREIGN KEY (payroll_run_id) REFERENCES public.payroll_runs(id) ON DELETE SET NULL;

CREATE TABLE public.job_postings (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    branch_id uuid REFERENCES public.branches(id) ON DELETE SET NULL,
    department_id uuid REFERENCES public.departments(id) ON DELETE SET NULL,
    
    -- بيانات الوظيفة
    job_code text NOT NULL,
    title text NOT NULL,
    title_en text,
    description text NOT NULL,
    description_en text,
    requirements text,
    responsibilities text,
    
    -- التصنيف
    job_category text CHECK (job_category IN (
        'engineering', 'sales', 'marketing', 'hr', 'finance', 'it', 
        'operations', 'customer_service', 'management', 'other'
    )),
    employment_type text NOT NULL CHECK (employment_type IN (
        'full_time', 'part_time', 'contract', 'temporary', 'internship', 'freelance'
    )),
    work_schedule text CHECK (work_schedule IN (
        'full_time', 'part_time', 'morning_shift', 'evening_shift', 'flexible'
    )),
    
    -- الموقع
    location text,
    is_remote boolean DEFAULT false,
    
    -- المتطلبات
    min_experience_years integer DEFAULT 0 CHECK (min_experience_years >= 0),
    max_experience_years integer,
    education_level text CHECK (education_level IN (
        'high_school', 'diploma', 'bachelor', 'master', 'phd', 'none'
    )),
    required_skills jsonb DEFAULT '[]'::jsonb,
    preferred_skills jsonb DEFAULT '[]'::jsonb,
    
    -- الراتب
    salary_min numeric CHECK (salary_min >= 0),
    salary_max numeric CHECK (salary_max >= 0),
    currency_id uuid REFERENCES public.currencies(id) ON DELETE SET NULL,
    salary_negotiable boolean DEFAULT false,
    
    -- التفاصيل
    number_of_positions integer DEFAULT 1 CHECK (number_of_positions > 0),
    gender_preference text CHECK (gender_preference IN ('male', 'female', 'any')) DEFAULT 'any',
    age_min integer CHECK (age_min >= 18),
    age_max integer,
    
    -- النشر
    posted_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    posted_date date NOT NULL DEFAULT CURRENT_DATE,
    application_deadline date,
    publication_channels jsonb DEFAULT '["company_website"]'::jsonb,
    
    -- الحالة
    status text DEFAULT 'draft' CHECK (status IN (
        'draft', 'published', 'closed', 'cancelled', 'filled'
    )),
    is_active boolean DEFAULT true,
    
    -- الإحصائيات
    views_count integer DEFAULT 0,
    applications_count integer DEFAULT 0,
    
    -- ملاحظات
    notes text,
    
    -- التواريخ
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    
    -- القيود
    UNIQUE(company_id, job_code),
    CHECK (salary_max IS NULL OR salary_max >= salary_min),
    CHECK (max_experience_years IS NULL OR max_experience_years >= min_experience_years),
    CHECK (age_max IS NULL OR age_max >= age_min)
);

-- ============================================================================
-- 📊 الفهارس
-- ============================================================================
CREATE INDEX idx_job_postings_company_id ON public.job_postings(company_id);
CREATE INDEX idx_job_postings_branch_id ON public.job_postings(branch_id);
CREATE INDEX idx_job_postings_department_id ON public.job_postings(department_id);
CREATE INDEX idx_job_postings_status ON public.job_postings(status);
CREATE INDEX idx_job_postings_published ON public.job_postings(status) WHERE status = 'published';
CREATE INDEX idx_job_postings_job_code ON public.job_postings(job_code);
CREATE INDEX idx_job_postings_category ON public.job_postings(job_category);

-- ============================================================================
-- 🔄 Trigger
-- ============================================================================
CREATE TRIGGER trg_job_postings_updated_at
    BEFORE UPDATE ON public.job_postings
    FOR EACH ROW
    EXECUTE FUNCTION update_updated_at();

CREATE TABLE public.candidates (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    
    -- البيانات الشخصية
    first_name text NOT NULL,
    last_name text NOT NULL,
    full_name text GENERATED ALWAYS AS (first_name || ' ' || last_name) STORED,
    email text NOT NULL,
    phone text,
    phone_2 text,
    
    -- البيانات الديموغرافية
    date_of_birth date,
    gender text CHECK (gender IN ('male', 'female', 'other')),
    nationality text,
    country_id uuid REFERENCES public.countries(id) ON DELETE SET NULL,
    city text,
    address text,
    
    -- المؤهلات
    education_level text CHECK (education_level IN (
        'high_school', 'diploma', 'bachelor', 'master', 'phd', 'none'
    )),
    university text,
    major text,
    graduation_year integer,
    gpa numeric(3, 2) CHECK (gpa >= 0 AND gpa <= 4),
    
    -- الخبرة
    total_experience_years numeric DEFAULT 0 CHECK (total_experience_years >= 0),
    current_position text,
    current_company text,
    current_salary numeric CHECK (current_salary >= 0),
    expected_salary numeric CHECK (expected_salary >= 0),
    currency_id uuid REFERENCES public.currencies(id) ON DELETE SET NULL,
    
    -- المهارات
    skills jsonb DEFAULT '[]'::jsonb,
    languages jsonb DEFAULT '[]'::jsonb,
    certifications jsonb DEFAULT '[]'::jsonb,
    
    -- المستندات
    resume_url text,
    cover_letter_url text,
    portfolio_url text,
    linkedin_url text,
    
    -- المصدر
    source text CHECK (source IN (
        'company_website', 'linkedin', 'indeed', 'referral', 'job_board', 
        'social_media', 'recruitment_agency', 'walk_in', 'other'
    )),
    referred_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    
    -- الحالة
    status text DEFAULT 'new' CHECK (status IN (
        'new', 'screening', 'interview', 'offer', 'hired', 'rejected', 'withdrawn'
    )),
    is_active boolean DEFAULT true,
    
    -- التقييم
    overall_rating numeric(3, 2) DEFAULT 0 CHECK (overall_rating >= 0 AND overall_rating <= 5),
    total_ratings integer DEFAULT 0,
    
    -- ملاحظات
    notes text,
    admin_notes text,
    
    -- التواريخ
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now()
);

-- ============================================================================
-- 📊 الفهارس
-- ============================================================================
CREATE INDEX idx_candidates_company_id ON public.candidates(company_id);
CREATE INDEX idx_candidates_email ON public.candidates(email);
CREATE INDEX idx_candidates_phone ON public.candidates(phone);
CREATE INDEX idx_candidates_status ON public.candidates(status);
CREATE INDEX idx_candidates_full_name ON public.candidates(full_name);
CREATE INDEX idx_candidates_source ON public.candidates(source);

-- ============================================================================
-- 🔄 Trigger
-- ============================================================================
CREATE TRIGGER trg_candidates_updated_at
    BEFORE UPDATE ON public.candidates
    FOR EACH ROW
    EXECUTE FUNCTION update_updated_at();

CREATE TABLE public.job_applications (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    job_posting_id uuid NOT NULL REFERENCES public.job_postings(id) ON DELETE CASCADE,
    candidate_id uuid NOT NULL REFERENCES public.candidates(id) ON DELETE CASCADE,
    
    -- بيانات الطلب
    application_date date NOT NULL DEFAULT CURRENT_DATE,
    cover_letter text,
    expected_salary numeric CHECK (expected_salary >= 0),
    available_from date,
    
    -- الأسئلة المخصصة
    custom_answers jsonb DEFAULT '{}'::jsonb,
    
    -- الحالة
    status text DEFAULT 'received' CHECK (status IN (
        'received', 'screening', 'shortlisted', 'interview', 
        'offer_sent', 'hired', 'rejected', 'withdrawn', 'on_hold'
    )),
    
    -- التقييم
    screening_score numeric(3, 2) CHECK (screening_score >= 0 AND screening_score <= 100),
    screening_notes text,
    screened_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    screened_at timestamp with time zone,
    
    -- الرفض
    rejection_reason text,
    rejected_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    rejected_at timestamp with time zone,
    
    -- الانسحاب
    withdrawal_reason text,
    withdrawn_at timestamp with time zone,
    
    -- ملاحظات
    admin_notes text,
    
    -- التواريخ
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    
    -- القيود
    UNIQUE(job_posting_id, candidate_id)
);

-- ============================================================================
-- 📊 الفهارس
-- ============================================================================
CREATE INDEX idx_job_applications_company_id ON public.job_applications(company_id);
CREATE INDEX idx_job_applications_job_posting_id ON public.job_applications(job_posting_id);
CREATE INDEX idx_job_applications_candidate_id ON public.job_applications(candidate_id);
CREATE INDEX idx_job_applications_status ON public.job_applications(status);
CREATE INDEX idx_job_applications_date ON public.job_applications(application_date);

-- ============================================================================
-- 🔄 Trigger
-- ============================================================================
CREATE TRIGGER trg_job_applications_updated_at
    BEFORE UPDATE ON public.job_applications
    FOR EACH ROW
    EXECUTE FUNCTION update_updated_at();

CREATE TABLE public.interviews (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    job_application_id uuid NOT NULL REFERENCES public.job_applications(id) ON DELETE CASCADE,
    candidate_id uuid NOT NULL REFERENCES public.candidates(id) ON DELETE CASCADE,
    
    -- نوع المقابلة
    interview_type text NOT NULL CHECK (interview_type IN (
        'phone_screen', 'technical', 'behavioral', 'panel', 'final', 'assessment'
    )),
    interview_round integer DEFAULT 1 CHECK (interview_round > 0),
    
    -- الموعد
    scheduled_date date NOT NULL,
    scheduled_time time NOT NULL,
    duration_minutes integer DEFAULT 60 CHECK (duration_minutes > 0),
    
    -- المكان
    location text,
    is_virtual boolean DEFAULT false,
    meeting_link text,
    meeting_platform text CHECK (meeting_platform IN ('zoom', 'teams', 'google_meet', 'other')),
    
    -- المقابِلون
    interviewers jsonb DEFAULT '[]'::jsonb,  -- مصفوفة من profile_ids
    primary_interviewer uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    
    -- الأسئلة
    questions jsonb DEFAULT '[]'::jsonb,
    
    -- الحالة
    status text DEFAULT 'scheduled' CHECK (status IN (
        'scheduled', 'completed', 'cancelled', 'no_show', 'rescheduled'
    )),
    
    -- التقييم
    rating numeric(3, 2) CHECK (rating >= 0 AND rating <= 5),
    strengths text,
    weaknesses text,
    feedback text,
    recommendation text CHECK (recommendation IN ('hire', 'maybe', 'no_hire')),
    
    -- النتائج
    attended boolean DEFAULT false,
    notes text,
    
    -- الإعادة الجدولة
    rescheduled_from_id uuid REFERENCES public.interviews(id) ON DELETE SET NULL,
    reschedule_reason text,
    
    -- التواريخ
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now()
);

-- ============================================================================
-- 📊 الفهارس
-- ============================================================================
CREATE INDEX idx_interviews_company_id ON public.interviews(company_id);
CREATE INDEX idx_interviews_job_application_id ON public.interviews(job_application_id);
CREATE INDEX idx_interviews_candidate_id ON public.interviews(candidate_id);
CREATE INDEX idx_interviews_scheduled_date ON public.interviews(scheduled_date);
CREATE INDEX idx_interviews_status ON public.interviews(status);
CREATE INDEX idx_interviews_scheduled ON public.interviews(status) WHERE status = 'scheduled';

-- ============================================================================
-- 🔄 Trigger
-- ============================================================================
CREATE TRIGGER trg_interviews_updated_at
    BEFORE UPDATE ON public.interviews
    FOR EACH ROW
    EXECUTE FUNCTION update_updated_at();

CREATE TABLE public.job_offers (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    job_application_id uuid NOT NULL REFERENCES public.job_applications(id) ON DELETE CASCADE,
    candidate_id uuid NOT NULL REFERENCES public.candidates(id) ON DELETE CASCADE,
    job_posting_id uuid REFERENCES public.job_postings(id) ON DELETE SET NULL,
    
    -- تفاصيل العرض
    position_title text NOT NULL,
    department_id uuid REFERENCES public.departments(id) ON DELETE SET NULL,
    branch_id uuid REFERENCES public.branches(id) ON DELETE SET NULL,
    
    -- الراتب والمزايا
    base_salary numeric NOT NULL CHECK (base_salary >= 0),
    currency_id uuid REFERENCES public.currencies(id) ON DELETE SET NULL,
    payment_frequency text DEFAULT 'monthly' CHECK (payment_frequency IN ('daily', 'weekly', 'monthly', 'yearly')),
    bonus_structure text,
    benefits jsonb DEFAULT '[]'::jsonb,
    
    -- تفاصيل الوظيفة
    employment_type text NOT NULL CHECK (employment_type IN (
        'full_time', 'part_time', 'contract', 'temporary', 'internship'
    )),
    work_schedule text,
    start_date date,
    probation_period_days integer DEFAULT 90 CHECK (probation_period_days >= 0),
    
    -- العرض
    offer_letter_url text,
    offer_date date NOT NULL DEFAULT CURRENT_DATE,
    expiry_date date NOT NULL,
    created_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    
    -- الحالة
    status text DEFAULT 'pending' CHECK (status IN (
        'draft', 'sent', 'accepted', 'declined', 'expired', 'withdrawn'
    )),
    
    -- القبول
    accepted_at timestamp with time zone,
    acceptance_notes text,
    
    -- الرفض
    declined_at timestamp with time zone,
    decline_reason text,
    
    -- السحب
    withdrawn_at timestamp with time zone,
    withdrawal_reason text,
    
    -- ملاحظات
    notes text,
    
    -- التواريخ
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    
    -- القيود
    CHECK (expiry_date >= offer_date)
);

-- ============================================================================
-- 📊 الفهارس
-- ============================================================================
CREATE INDEX idx_job_offers_company_id ON public.job_offers(company_id);
CREATE INDEX idx_job_offers_job_application_id ON public.job_offers(job_application_id);
CREATE INDEX idx_job_offers_candidate_id ON public.job_offers(candidate_id);
CREATE INDEX idx_job_offers_status ON public.job_offers(status);
CREATE INDEX idx_job_offers_expiry_date ON public.job_offers(expiry_date);

-- ============================================================================
-- 🔄 Trigger
-- ============================================================================
CREATE TRIGGER trg_job_offers_updated_at
    BEFORE UPDATE ON public.job_offers
    FOR EACH ROW
    EXECUTE FUNCTION update_updated_at();

CREATE TABLE public.hiring (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    job_offer_id uuid NOT NULL REFERENCES public.job_offers(id) ON DELETE CASCADE,
    candidate_id uuid NOT NULL REFERENCES public.candidates(id) ON DELETE CASCADE,
    employee_id uuid REFERENCES public.employees(id) ON DELETE SET NULL,
    
    -- تفاصيل التوظيف
    hire_date date NOT NULL,
    position_title text NOT NULL,
    department_id uuid REFERENCES public.departments(id) ON DELETE SET NULL,
    branch_id uuid REFERENCES public.branches(id) ON DELETE SET NULL,
    manager_id uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    
    -- الراتب
    base_salary numeric NOT NULL CHECK (base_salary >= 0),
    currency_id uuid REFERENCES public.currencies(id) ON DELETE SET NULL,
    payment_frequency text DEFAULT 'monthly',
    
    -- الموظف الجديد
    employee_code text,
    email text NOT NULL,
    username text,
    temporary_password text,
    
    -- الإعداد
    onboarding_status text DEFAULT 'pending' CHECK (onboarding_status IN (
        'pending', 'in_progress', 'completed', 'cancelled'
    )),
    onboarding_checklist jsonb DEFAULT '[]'::jsonb,
    
    -- المستندات المطلوبة
    required_documents jsonb DEFAULT '[]'::jsonb,
    documents_received jsonb DEFAULT '[]'::jsonb,
    
    -- الحالة
    status text DEFAULT 'pending' CHECK (status IN (
        'pending', 'approved', 'completed', 'cancelled'
    )),
    
    -- الموافقة
    approved_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    approved_at timestamp with time zone,
    
    -- الإلغاء
    cancelled_at timestamp with time zone,
    cancellation_reason text,
    
    -- ملاحظات
    notes text,
    
    -- التواريخ
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now()
);

-- ============================================================================
-- 📊 الفهارس
-- ============================================================================
CREATE INDEX idx_hiring_company_id ON public.hiring(company_id);
CREATE INDEX idx_hiring_job_offer_id ON public.hiring(job_offer_id);
CREATE INDEX idx_hiring_candidate_id ON public.hiring(candidate_id);
CREATE INDEX idx_hiring_employee_id ON public.hiring(employee_id);
CREATE INDEX idx_hiring_hire_date ON public.hiring(hire_date);
CREATE INDEX idx_hiring_status ON public.hiring(status);

-- ============================================================================
-- 🔄 Trigger
-- ============================================================================
CREATE TRIGGER trg_hiring_updated_at
    BEFORE UPDATE ON public.hiring
    FOR EACH ROW
    EXECUTE FUNCTION update_updated_at();

CREATE TABLE public.employee_documents (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    employee_id uuid NOT NULL REFERENCES public.employees(id) ON DELETE CASCADE,
    
    -- بيانات المستند
    document_type text NOT NULL CHECK (document_type IN (
        'national_id', 'passport', 'residence_permit', 'work_permit',
        'education_certificate', 'experience_certificate', 'medical_report',
        'contract', 'salary_certificate', 'bank_account', 'photo',
        'driving_license', 'other'
    )),
    document_name text NOT NULL,
    document_number text,
    
    -- الملف
    file_url text NOT NULL,
    file_name text NOT NULL,
    file_size integer CHECK (file_size > 0),
    file_type text CHECK (file_type IN ('pdf', 'image', 'doc', 'other')),
    
    -- التواريخ
    issue_date date,
    expiry_date date,
    upload_date date NOT NULL DEFAULT CURRENT_DATE,
    
    -- الحالة
    status text DEFAULT 'active' CHECK (status IN ('active', 'expired', 'revoked')),
    is_verified boolean DEFAULT false,
    verified_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    verified_at timestamp with time zone,
    
    -- ملاحظات
    notes text,
    
    -- التواريخ
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    
    -- القيود
    CHECK (expiry_date IS NULL OR issue_date IS NULL OR expiry_date > issue_date)
);

-- ============================================================================
-- 📊 الفهارس
-- ============================================================================
CREATE INDEX idx_employee_documents_company_id ON public.employee_documents(company_id);
CREATE INDEX idx_employee_documents_employee_id ON public.employee_documents(employee_id);
CREATE INDEX idx_employee_documents_document_type ON public.employee_documents(document_type);
CREATE INDEX idx_employee_documents_expiry_date ON public.employee_documents(expiry_date) WHERE expiry_date IS NOT NULL;
CREATE INDEX idx_employee_documents_status ON public.employee_documents(status);
CREATE INDEX idx_employee_documents_expired ON public.employee_documents(status) WHERE status = 'expired';

-- ============================================================================
-- 🔄 Trigger
-- ============================================================================
CREATE TRIGGER trg_employee_documents_updated_at
    BEFORE UPDATE ON public.employee_documents
    FOR EACH ROW
    EXECUTE FUNCTION update_updated_at();


CREATE TABLE public.resignations (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    employee_id uuid NOT NULL REFERENCES public.employees(id) ON DELETE CASCADE,
    branch_id uuid REFERENCES public.branches(id) ON DELETE SET NULL,
    
    -- تفاصيل الاستقالة
    resignation_date date NOT NULL DEFAULT CURRENT_DATE,
    last_working_day date NOT NULL,
    notice_period_days integer NOT NULL DEFAULT 30 CHECK (notice_period_days >= 0),
    
    -- السبب
    reason_category text CHECK (reason_category IN (
        'better_opportunity', 'salary', 'work_environment', 'career_growth',
        'relocation', 'personal_reasons', 'health', 'retirement', 'other'
    )),
    reason text NOT NULL,
    detailed_reason text,
    
    -- البدائل المقترحة
    willing_to_negotiate boolean DEFAULT false,
    counter_offer_accepted boolean DEFAULT false,
    
    -- الخروج
    exit_interview_scheduled boolean DEFAULT false,
    exit_interview_date date,
    exit_interview_notes text,
    
    -- التسليم
    handover_status text DEFAULT 'pending' CHECK (handover_status IN (
        'pending', 'in_progress', 'completed'
    )),
    handover_to uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    handover_notes text,
    
    -- الحالة
    status text DEFAULT 'submitted' CHECK (status IN (
        'submitted', 'under_review', 'approved', 'rejected', 'cancelled', 'completed'
    )),
    
    -- الموافقة
    submitted_to uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    approved_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    approved_at timestamp with time zone,
    
    -- الرفض
    rejected_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    rejected_at timestamp with time zone,
    rejection_reason text,
    
    -- الإلغاء
    cancelled_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    cancelled_at timestamp with time zone,
    cancellation_reason text,
    
    -- ملاحظات
    admin_notes text,
    
    -- التواريخ
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    
    -- القيود
    CHECK (last_working_day >= resignation_date)
);

-- ============================================================================
-- 📊 الفهارس
-- ============================================================================
CREATE INDEX idx_resignations_company_id ON public.resignations(company_id);
CREATE INDEX idx_resignations_employee_id ON public.resignations(employee_id);
CREATE INDEX idx_resignations_branch_id ON public.resignations(branch_id);
CREATE INDEX idx_resignations_status ON public.resignations(status);
CREATE INDEX idx_resignations_last_working_day ON public.resignations(last_working_day);
CREATE INDEX idx_resignations_submitted ON public.resignations(status) WHERE status = 'submitted';

-- ============================================================================
-- 🔄 Trigger
-- ============================================================================
CREATE TRIGGER trg_resignations_updated_at
    BEFORE UPDATE ON public.resignations
    FOR EACH ROW
    EXECUTE FUNCTION update_updated_at();

CREATE TABLE public.termination_records (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    employee_id uuid NOT NULL REFERENCES public.employees(id) ON DELETE CASCADE,
    branch_id uuid REFERENCES public.branches(id) ON DELETE SET NULL,
    
    -- نوع الإنهاء
    termination_type text NOT NULL CHECK (termination_type IN (
        'voluntary', 'involuntary', 'layoff', 'for_cause', 'mutual_agreement', 'retirement'
    )),
    
    -- التواريخ
    termination_date date NOT NULL,
    last_working_day date NOT NULL,
    notice_given boolean DEFAULT false,
    notice_period_days integer DEFAULT 0 CHECK (notice_period_days >= 0),
    
    -- السبب
    reason_category text CHECK (reason_category IN (
        'performance', 'misconduct', 'restructuring', 'position_eliminated',
        'resignation', 'retirement', 'medical', 'other'
    )),
    reason text NOT NULL,
    detailed_reason text,
    
    -- المستحقات
    final_salary_paid boolean DEFAULT false,
    final_salary_amount numeric DEFAULT 0 CHECK (final_salary_amount >= 0),
    severance_amount numeric DEFAULT 0 CHECK (severance_amount >= 0),
    unused_leave_days numeric DEFAULT 0 CHECK (unused_leave_days >= 0),
    unused_leave_amount numeric DEFAULT 0 CHECK (unused_leave_amount >= 0),
    
    -- الموافقة
    terminated_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    approved_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    approved_at timestamp with time zone,
    
    -- الإقرار
    employee_acknowledged boolean DEFAULT false,
    acknowledged_at timestamp with time zone,
    exit_interview_completed boolean DEFAULT false,
    
    -- ملاحظات
    notes text,
    admin_notes text,
    
    -- التواريخ
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    
    -- القيود
    CHECK (last_working_day >= termination_date)
);

-- ============================================================================
-- 📊 الفهارس
-- ============================================================================
CREATE INDEX idx_termination_records_company_id ON public.termination_records(company_id);
CREATE INDEX idx_termination_records_employee_id ON public.termination_records(employee_id);
CREATE INDEX idx_termination_records_termination_date ON public.termination_records(termination_date);
CREATE INDEX idx_termination_records_type ON public.termination_records(termination_type);

-- ============================================================================
-- 🔄 Trigger
-- ============================================================================
CREATE TRIGGER trg_termination_records_updated_at
    BEFORE UPDATE ON public.termination_records
    FOR EACH ROW
    EXECUTE FUNCTION update_updated_at();

CREATE TABLE public.contracts (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    employee_id uuid NOT NULL REFERENCES public.employees(id) ON DELETE CASCADE,
    branch_id uuid REFERENCES public.branches(id) ON DELETE SET NULL,
    department_id uuid REFERENCES public.departments(id) ON DELETE SET NULL,
    
    -- رقم العقد
    contract_number text NOT NULL,
    contract_version integer DEFAULT 1 CHECK (contract_version > 0),
    
    -- نوع العقد
    contract_type text NOT NULL CHECK (contract_type IN (
        'permanent', 'fixed_term', 'temporary', 'part_time', 
        'freelance', 'internship', 'probation', 'consultancy'
    )),
    
    -- تواريخ العقد
    start_date date NOT NULL,
    end_date date,  -- NULL = عقد دائم
    signed_date date,
    
    -- فترة الاختبار
    probation_period_days integer DEFAULT 0 CHECK (probation_period_days >= 0),
    probation_end_date date,
    
    -- شروط العقد
    notice_period_days integer DEFAULT 30 CHECK (notice_period_days >= 0),
    renewal_type text CHECK (renewal_type IN ('automatic', 'manual', 'none')),
    max_renewals integer CHECK (max_renewals >= 0),
    current_renewals integer DEFAULT 0 CHECK (current_renewals >= 0),
    
    -- تفاصيل الوظيفة في العقد
    position_title text NOT NULL,
    job_description text,
    responsibilities text,
    
    -- الراتب والمزايا
    base_salary numeric NOT NULL CHECK (base_salary >= 0),
    currency_id uuid REFERENCES public.currencies(id) ON DELETE SET NULL,
    payment_frequency text DEFAULT 'monthly' 
        CHECK (payment_frequency IN ('daily', 'weekly', 'monthly', 'yearly')),
    
    -- البدلات
    housing_allowance numeric DEFAULT 0 CHECK (housing_allowance >= 0),
    transportation_allowance numeric DEFAULT 0 CHECK (transportation_allowance >= 0),
    food_allowance numeric DEFAULT 0 CHECK (food_allowance >= 0),
    phone_allowance numeric DEFAULT 0 CHECK (phone_allowance >= 0),
    other_allowances numeric DEFAULT 0 CHECK (other_allowances >= 0),
    
    -- الخصومات الثابتة
    tax_rate numeric DEFAULT 0 CHECK (tax_rate >= 0 AND tax_rate <= 100),
    insurance_rate numeric DEFAULT 0 CHECK (insurance_rate >= 0 AND insurance_rate <= 100),
    
    -- جدول العمل
    working_hours_per_week numeric DEFAULT 40 CHECK (working_hours_per_week > 0),
    working_days jsonb DEFAULT '["sun","mon","tue","wed","thu"]'::jsonb,
    work_schedule text,
    
    -- بنود العقد
    non_compete_clause boolean DEFAULT false,
    non_compete_period_months integer,
    confidentiality_clause boolean DEFAULT true,
    termination_clauses text,
    special_terms text,
    
    -- المستندات
    contract_document_url text,
    signed_document_url text,
    
    -- الأطراف الموقعة
    signed_by_employee boolean DEFAULT false,
    employee_signed_at timestamp with time zone,
    signed_by_company uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    company_signed_at timestamp with time zone,
    
    -- الحالة
    status text DEFAULT 'draft' CHECK (status IN (
        'draft', 'pending_signature', 'active', 'expired', 
        'terminated', 'cancelled', 'renewed'
    )),
    
    -- الإنهاء المبكر
    early_termination_date date,
    early_termination_reason text,
    terminated_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    
    -- ملاحظات
    notes text,
    admin_notes text,
    
    -- التواريخ
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    
    -- القيود
    UNIQUE(company_id, contract_number, contract_version),
    CHECK (end_date IS NULL OR end_date >= start_date),
    CHECK (probation_end_date IS NULL OR probation_end_date >= start_date),
    CHECK (NOT non_compete_clause OR non_compete_period_months IS NOT NULL)
);

-- ============================================================================
-- 📊 الفهارس
-- ============================================================================
CREATE INDEX idx_contracts_company_id ON public.contracts(company_id);
CREATE INDEX idx_contracts_employee_id ON public.contracts(employee_id);
CREATE INDEX idx_contracts_branch_id ON public.contracts(branch_id);
CREATE INDEX idx_contracts_status ON public.contracts(status);
CREATE INDEX idx_contracts_active ON public.contracts(status) WHERE status = 'active';
CREATE INDEX idx_contracts_start_date ON public.contracts(start_date);
CREATE INDEX idx_contracts_end_date ON public.contracts(end_date) WHERE end_date IS NOT NULL;
CREATE INDEX idx_contracts_expiring_soon ON public.contracts(end_date) 
    WHERE status = 'active' AND end_date IS NOT NULL;
CREATE INDEX idx_contracts_contract_number ON public.contracts(contract_number);

-- ============================================================================
-- 🔄 Trigger
-- ============================================================================
CREATE TRIGGER trg_contracts_updated_at
    BEFORE UPDATE ON public.contracts
    FOR EACH ROW
    EXECUTE FUNCTION update_updated_at();

CREATE TABLE public.contract_attachments (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    contract_id uuid NOT NULL REFERENCES public.contracts(id) ON DELETE CASCADE,
    
    -- بيانات الملف
    attachment_type text NOT NULL CHECK (attachment_type IN (
        'contract_document', 'signed_copy', 'amendment', 'addendum',
        'id_copy', 'education_certificate', 'other'
    )),
    file_name text NOT NULL,
    file_url text NOT NULL,
    file_size integer CHECK (file_size > 0),
    file_type text,
    
    -- الوصف
    description text,
    upload_date date NOT NULL DEFAULT CURRENT_DATE,
    uploaded_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    
    -- التواريخ
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now()
);

-- ============================================================================
-- 📊 الفهارس
-- ============================================================================
CREATE INDEX idx_contract_attachments_company_id ON public.contract_attachments(company_id);
CREATE INDEX idx_contract_attachments_contract_id ON public.contract_attachments(contract_id);
CREATE INDEX idx_contract_attachments_type ON public.contract_attachments(attachment_type);

-- ============================================================================
-- 🔄 Trigger
-- ============================================================================
CREATE TRIGGER trg_contract_attachments_updated_at
    BEFORE UPDATE ON public.contract_attachments
    FOR EACH ROW
    EXECUTE FUNCTION update_updated_at();

CREATE TABLE public.contract_renewals (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    old_contract_id uuid NOT NULL REFERENCES public.contracts(id) ON DELETE CASCADE,
    new_contract_id uuid REFERENCES public.contracts(id) ON DELETE SET NULL,
    employee_id uuid NOT NULL REFERENCES public.employees(id) ON DELETE CASCADE,
    
    -- بيانات التجديد
    renewal_number integer NOT NULL CHECK (renewal_number > 0),
    renewal_date date NOT NULL DEFAULT CURRENT_DATE,
    
    -- التغييرات
    salary_change numeric DEFAULT 0,
    salary_change_percentage numeric DEFAULT 0,
    position_change boolean DEFAULT false,
    terms_changed boolean DEFAULT false,
    changes_summary text,
    
    -- الموافقة
    requested_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    approved_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    approved_at timestamp with time zone,
    
    -- الحالة
    status text DEFAULT 'pending' CHECK (status IN ('pending', 'approved', 'rejected', 'completed')),
    
    -- ملاحظات
    notes text,
    
    -- التواريخ
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now()
);

-- ============================================================================
-- 📊 الفهارس
-- ============================================================================
CREATE INDEX idx_contract_renewals_company_id ON public.contract_renewals(company_id);
CREATE INDEX idx_contract_renewals_old_contract_id ON public.contract_renewals(old_contract_id);
CREATE INDEX idx_contract_renewals_new_contract_id ON public.contract_renewals(new_contract_id);
CREATE INDEX idx_contract_renewals_employee_id ON public.contract_renewals(employee_id);
CREATE INDEX idx_contract_renewals_status ON public.contract_renewals(status);

-- ============================================================================
-- 🔄 Trigger
-- ============================================================================
CREATE TRIGGER trg_contract_renewals_updated_at
    BEFORE UPDATE ON public.contract_renewals
    FOR EACH ROW
    EXECUTE FUNCTION update_updated_at();

CREATE TABLE public.promotions (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    employee_id uuid NOT NULL REFERENCES public.employees(id) ON DELETE CASCADE,
    
    -- معلومات الترقية
    promotion_date date NOT NULL DEFAULT CURRENT_DATE,
    effective_date date NOT NULL,
    
    -- المنصب السابق
    previous_position text NOT NULL,
    previous_department_id uuid REFERENCES public.departments(id) ON DELETE SET NULL,
    previous_branch_id uuid REFERENCES public.branches(id) ON DELETE SET NULL,
    previous_grade_id uuid REFERENCES public.grades(id) ON DELETE SET NULL,
    previous_salary numeric NOT NULL CHECK (previous_salary >= 0),
    
    -- المنصب الجديد
    new_position text NOT NULL,
    new_department_id uuid REFERENCES public.departments(id) ON DELETE SET NULL,
    new_branch_id uuid REFERENCES public.branches(id) ON DELETE SET NULL,
    new_grade_id uuid REFERENCES public.grades(id) ON DELETE SET NULL,
    new_salary numeric NOT NULL CHECK (new_salary >= 0),
    
    -- التغييرات
    salary_increase numeric GENERATED ALWAYS AS (new_salary - previous_salary) STORED,
    salary_increase_percentage numeric GENERATED ALWAYS AS (
        CASE WHEN previous_salary > 0 THEN 
            ((new_salary - previous_salary) / previous_salary) * 100 
        ELSE 0 END
    ) STORED,
    
    -- نوع الترقية
    promotion_type text NOT NULL CHECK (promotion_type IN (
        'vertical', 'horizontal', 'title_change', 'salary_adjustment', 
        'department_transfer', 'branch_transfer', 'demotion'
    )),
    
    -- السبب
    reason_category text CHECK (reason_category IN (
        'performance', 'annual_review', 'restructuring', 'market_adjustment',
        'qualification', 'experience', 'merit', 'special_achievement'
    )),
    reason text NOT NULL,
    detailed_reason text,
    
    -- التقييم المرتبط
    performance_rating numeric(3, 2) CHECK (performance_rating >= 0 AND performance_rating <= 5),
    evaluation_period_start date,
    evaluation_period_end date,
    
    -- الموافقات
    requested_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    recommended_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    approved_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    approved_at timestamp with time zone,
    
    -- الحالة
    status text DEFAULT 'pending' CHECK (status IN (
        'draft', 'pending', 'approved', 'rejected', 'cancelled', 'implemented'
    )),
    
    -- الرفض
    rejected_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    rejected_at timestamp with time zone,
    rejection_reason text,
    
    -- الإلغاء
    cancelled_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    cancelled_at timestamp with time zone,
    cancellation_reason text,
    
    -- العقد الجديد
    new_contract_id uuid REFERENCES public.contracts(id) ON DELETE SET NULL,
    requires_new_contract boolean DEFAULT false,
    
    -- الإعلان
    announcement_date date,
    announcement_text text,
    is_public boolean DEFAULT false,
    
    -- ملاحظات
    notes text,
    admin_notes text,
    
    -- التواريخ
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    
    -- القيود
    CHECK (effective_date >= promotion_date),
    CHECK (new_salary >= 0),
    CHECK (promotion_type != 'demotion' OR new_salary <= previous_salary)
);

-- ============================================================================
-- 📊 الفهارس
-- ============================================================================
CREATE INDEX idx_promotions_company_id ON public.promotions(company_id);
CREATE INDEX idx_promotions_employee_id ON public.promotions(employee_id);
CREATE INDEX idx_promotions_promotion_date ON public.promotions(promotion_date);
CREATE INDEX idx_promotions_effective_date ON public.promotions(effective_date);
CREATE INDEX idx_promotions_status ON public.promotions(status);
CREATE INDEX idx_promotions_pending ON public.promotions(status) WHERE status = 'pending';
CREATE INDEX idx_promotions_approved ON public.promotions(status) WHERE status = 'approved';
CREATE INDEX idx_promotions_type ON public.promotions(promotion_type);

-- ============================================================================
-- 🔄 Trigger
-- ============================================================================
CREATE TRIGGER trg_promotions_updated_at
    BEFORE UPDATE ON public.promotions
    FOR EACH ROW
    EXECUTE FUNCTION update_updated_at();

CREATE TABLE public.promotion_history (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    employee_id uuid NOT NULL REFERENCES public.employees(id) ON DELETE CASCADE,
    promotion_id uuid REFERENCES public.promotions(id) ON DELETE CASCADE,
    
    -- ترتيب الترقية في مسيرة الموظف
    sequence_number integer NOT NULL CHECK (sequence_number > 0),
    
    -- المنصب
    position text NOT NULL,
    department_id uuid REFERENCES public.departments(id) ON DELETE SET NULL,
    branch_id uuid REFERENCES public.branches(id) ON DELETE SET NULL,
    grade_id uuid REFERENCES public.grades(id) ON DELETE SET NULL,
    
    -- الراتب
    salary numeric NOT NULL CHECK (salary >= 0),
    currency_id uuid REFERENCES public.currencies(id) ON DELETE SET NULL,
    
    -- التواريخ
    start_date date NOT NULL,
    end_date date,  -- NULL = المنصب الحالي
    
    -- السبب
    change_reason text,
    
    -- التواريخ
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    
    -- القيود
    UNIQUE(employee_id, sequence_number),
    CHECK (end_date IS NULL OR end_date >= start_date)
);

-- ============================================================================
-- 📊 الفهارس
-- ============================================================================
CREATE INDEX idx_promotion_history_company_id ON public.promotion_history(company_id);
CREATE INDEX idx_promotion_history_employee_id ON public.promotion_history(employee_id);
CREATE INDEX idx_promotion_history_sequence ON public.promotion_history(employee_id, sequence_number);
CREATE INDEX idx_promotion_history_current ON public.promotion_history(employee_id) WHERE end_date IS NULL;

-- ============================================================================
-- 🔄 Trigger
-- ============================================================================
CREATE TRIGGER trg_promotion_history_updated_at
    BEFORE UPDATE ON public.promotion_history
    FOR EACH ROW
    EXECUTE FUNCTION update_updated_at();

CREATE TABLE public.manifests (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    branch_id uuid REFERENCES public.branches(id) ON DELETE SET NULL,
    
    -- بيانات المانيست
    manifest_number text NOT NULL,
    manifest_date date NOT NULL DEFAULT CURRENT_DATE,
    manifest_type text NOT NULL CHECK (manifest_type IN (
        'pickup', 'delivery', 'return', 'transfer', 'collection'
    )),
    
    -- المندوب المسؤول
    representative_id uuid REFERENCES public.representatives(id) ON DELETE SET NULL,
    assigned_to uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    
    -- الإحصائيات
    total_shipments integer DEFAULT 0 CHECK (total_shipments >= 0),
    total_amount numeric DEFAULT 0 CHECK (total_amount >= 0),
    total_weight numeric DEFAULT 0 CHECK (total_weight >= 0),
    total_volume numeric DEFAULT 0 CHECK (total_volume >= 0),
    
    -- العملة
    currency_id uuid REFERENCES public.currencies(id) ON DELETE SET NULL,
    
    -- المانيست المرتبط (للنقل بين الفروع)
    source_branch_id uuid REFERENCES public.branches(id) ON DELETE SET NULL,
    destination_branch_id uuid REFERENCES public.branches(id) ON DELETE SET NULL,
    parent_manifest_id uuid REFERENCES public.manifests(id) ON DELETE SET NULL,
    
    -- الحالة
    status text DEFAULT 'draft' CHECK (status IN (
        'draft', 'open', 'in_progress', 'completed', 'closed', 'cancelled'
    )),
    
    -- الإغلاق
    closed_at timestamp with time zone,
    closed_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    closing_notes text,
    
    -- المستندات
    manifest_document_url text,
    signature_url text,
    
    -- ملاحظات
    notes text,
    
    -- التواريخ
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    
    -- القيود
    UNIQUE(company_id, manifest_number)
);

-- ============================================================================
-- 📊 الفهارس
-- ============================================================================
CREATE INDEX idx_manifests_company_id ON public.manifests(company_id);
CREATE INDEX idx_manifests_branch_id ON public.manifests(branch_id);
CREATE INDEX idx_manifests_representative_id ON public.manifests(representative_id);
CREATE INDEX idx_manifests_manifest_date ON public.manifests(manifest_date);
CREATE INDEX idx_manifests_status ON public.manifests(status);
CREATE INDEX idx_manifests_open ON public.manifests(status) WHERE status = 'open';
CREATE INDEX idx_manifests_in_progress ON public.manifests(status) WHERE status = 'in_progress';

-- ============================================================================
-- 🔄 Trigger
-- ============================================================================
CREATE TRIGGER trg_manifests_updated_at
    BEFORE UPDATE ON public.manifests
    FOR EACH ROW
    EXECUTE FUNCTION update_updated_at();

CREATE TABLE public.manifest_items (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    manifest_id uuid NOT NULL REFERENCES public.manifests(id) ON DELETE CASCADE,
    shipment_id uuid NOT NULL,
    
    -- الترتيب
    sequence_number integer NOT NULL CHECK (sequence_number > 0),
    
    -- البيانات المالية
    amount numeric DEFAULT 0 CHECK (amount >= 0),
    currency_id uuid REFERENCES public.currencies(id) ON DELETE SET NULL,
    
    -- الحالة
    status text DEFAULT 'pending' CHECK (status IN (
        'pending', 'picked_up', 'in_transit', 'delivered', 'failed', 'returned'
    )),
    
    -- التفاصيل
    pickup_time timestamp with time zone,
    delivery_time timestamp with time zone,
    picked_up_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    delivered_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    
    -- الموقع
    pickup_location jsonb,
    delivery_location jsonb,
    
    -- ملاحظات
    notes text,
    
    -- التواريخ
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    
    -- القيود
    UNIQUE(manifest_id, shipment_id),
    UNIQUE(manifest_id, sequence_number)
);

-- ============================================================================
-- 📊 الفهارس
-- ============================================================================
CREATE INDEX idx_manifest_items_company_id ON public.manifest_items(company_id);
CREATE INDEX idx_manifest_items_manifest_id ON public.manifest_items(manifest_id);
CREATE INDEX idx_manifest_items_shipment_id ON public.manifest_items(shipment_id);
CREATE INDEX idx_manifest_items_status ON public.manifest_items(status);

-- ============================================================================
-- 🔄 Trigger
-- ============================================================================
CREATE TRIGGER trg_manifest_items_updated_at
    BEFORE UPDATE ON public.manifest_items
    FOR EACH ROW
    EXECUTE FUNCTION update_updated_at();
    
CREATE TABLE public.shipment_tracking (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    shipment_id uuid NOT NULL,
    
    -- التتبع
    tracking_number text NOT NULL,
    tracking_date timestamp with time zone NOT NULL DEFAULT now(),
    
    -- الموقع
    location text,
    city text,
    state text,
    country text,
    latitude numeric(10, 6),
    longitude numeric(10, 6),
    
    -- الحالة
    status text NOT NULL CHECK (status IN (
        'created', 'picked_up', 'in_transit', 'at_facility', 'out_for_delivery',
        'delivered', 'failed_delivery', 'returned', 'cancelled'
    )),
    
    -- التفاصيل
    description text,
    notes text,
    
    -- الموظف المسؤول
    handled_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    handled_by_name text,
    
    -- المانيست
    manifest_id uuid REFERENCES public.manifests(id) ON DELETE SET NULL,
    
    -- المستندات
    attachment_urls jsonb DEFAULT '[]'::jsonb,
    
    -- التواريخ
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now()
);

-- ============================================================================
-- 📊 الفهارس
-- ============================================================================
CREATE INDEX idx_shipment_tracking_company_id ON public.shipment_tracking(company_id);
CREATE INDEX idx_shipment_tracking_shipment_id ON public.shipment_tracking(shipment_id);
CREATE INDEX idx_shipment_tracking_tracking_number ON public.shipment_tracking(tracking_number);
CREATE INDEX idx_shipment_tracking_date ON public.shipment_tracking(tracking_date DESC);
CREATE INDEX idx_shipment_tracking_status ON public.shipment_tracking(status);

-- ============================================================================
-- 🔄 Trigger
-- ============================================================================
CREATE TRIGGER trg_shipment_tracking_updated_at
    BEFORE UPDATE ON public.shipment_tracking
    FOR EACH ROW
    EXECUTE FUNCTION update_updated_at();

CREATE TABLE public.shipment_statuses (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    
    -- بيانات الحالة
    status_code text NOT NULL,
    status_name text NOT NULL,
    status_name_en text,
    description text,
    
    -- التصنيف
    category text CHECK (category IN (
        'pending', 'in_progress', 'completed', 'failed', 'returned', 'cancelled'
    )),
    
    -- الإعدادات
    is_final boolean DEFAULT false,
    requires_action boolean DEFAULT false,
    action_type text CHECK (action_type IN (
        'pickup', 'delivery', 'return', 'call', 'reschedule', 'none'
    )),
    
    -- الإشعارات
    notify_customer boolean DEFAULT true,
    notify_merchant boolean DEFAULT true,
    notification_template text,
    
    -- الألوان والأيقونات
    color text DEFAULT '#6B7280',
    icon text,
    
    -- الترتيب
    sort_order integer DEFAULT 0,
    
    -- الحالة
    is_active boolean DEFAULT true,
    is_system boolean DEFAULT false,  -- حالة نظامية لا يمكن حذفها
    
    -- التواريخ
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    
    -- القيود
    UNIQUE(company_id, status_code)
);

-- ============================================================================
-- 📊 الفهارس
-- ============================================================================
CREATE INDEX idx_shipment_statuses_company_id ON public.shipment_statuses(company_id);
CREATE INDEX idx_shipment_statuses_code ON public.shipment_statuses(status_code);
CREATE INDEX idx_shipment_statuses_category ON public.shipment_statuses(category);
CREATE INDEX idx_shipment_statuses_active ON public.shipment_statuses(is_active) WHERE is_active = true;

-- ============================================================================
-- 🔄 Trigger
-- ============================================================================
CREATE TRIGGER trg_shipment_statuses_updated_at
    BEFORE UPDATE ON public.shipment_statuses
    FOR EACH ROW
    EXECUTE FUNCTION update_updated_at();

CREATE TABLE public.settlements (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    branch_id uuid REFERENCES public.branches(id) ON DELETE SET NULL,
    
    -- بيانات التسوية
    settlement_number text NOT NULL,
    settlement_date date NOT NULL DEFAULT CURRENT_DATE,
    settlement_type text NOT NULL CHECK (settlement_type IN (
        'representative', 'merchant', 'agent', 'branch'
    )),
    
    -- الطرف
    representative_id uuid REFERENCES public.representatives(id) ON DELETE SET NULL,
    merchant_id uuid REFERENCES public.merchants(id) ON DELETE SET NULL,
    profile_id uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    
    -- الفترة
    period_start date NOT NULL,
    period_end date NOT NULL,
    
    -- المبالغ
    total_collected numeric DEFAULT 0 CHECK (total_collected >= 0),
    total_delivered numeric DEFAULT 0 CHECK (total_delivered >= 0),
    total_returns numeric DEFAULT 0 CHECK (total_returns >= 0),
    commission_amount numeric DEFAULT 0 CHECK (commission_amount >= 0),
    deductions_amount numeric DEFAULT 0 CHECK (deductions_amount >= 0),
    advances_amount numeric DEFAULT 0 CHECK (advances_amount >= 0),
    net_amount numeric GENERATED ALWAYS AS (
        total_collected - total_returns - commission_amount - deductions_amount - advances_amount
    ) STORED,
    
    -- العملة
    currency_id uuid REFERENCES public.currencies(id) ON DELETE SET NULL,
    
    -- الإحصائيات
    total_shipments integer DEFAULT 0,
    delivered_count integer DEFAULT 0,
    returned_count integer DEFAULT 0,
    failed_count integer DEFAULT 0,
    
    -- الدفع
    payment_method text CHECK (payment_method IN (
        'cash', 'bank_transfer', 'check', 'credit_card', 'mobile_wallet'
    )),
    payment_reference text,
    payment_date date,
    paid_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    
    -- الحالة
    status text DEFAULT 'pending' CHECK (status IN (
        'pending', 'approved', 'paid', 'rejected', 'cancelled'
    )),
    
    -- الموافقة
    approved_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    approved_at timestamp with time zone,
    
    -- الرفض
    rejected_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    rejected_at timestamp with time zone,
    rejection_reason text,
    
    -- المستندات
    settlement_document_url text,
    receipt_url text,
    
    -- ملاحظات
    notes text,
    
    -- التواريخ
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    
    -- القيود
    UNIQUE(company_id, settlement_number),
    CHECK (period_end >= period_start)
);

-- ============================================================================
-- 📊 الفهارس
-- ============================================================================
CREATE INDEX idx_settlements_company_id ON public.settlements(company_id);
CREATE INDEX idx_settlements_branch_id ON public.settlements(branch_id);
CREATE INDEX idx_settlements_representative_id ON public.settlements(representative_id);
CREATE INDEX idx_settlements_merchant_id ON public.settlements(merchant_id);
CREATE INDEX idx_settlements_settlement_date ON public.settlements(settlement_date);
CREATE INDEX idx_settlements_status ON public.settlements(status);
CREATE INDEX idx_settlements_pending ON public.settlements(status) WHERE status = 'pending';

-- ============================================================================
-- 🔄 Trigger
-- ============================================================================
CREATE TRIGGER trg_settlements_updated_at
    BEFORE UPDATE ON public.settlements
    FOR EACH ROW
    EXECUTE FUNCTION update_updated_at();

CREATE TABLE public.settlement_items (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    settlement_id uuid NOT NULL REFERENCES public.settlements(id) ON DELETE CASCADE,
    shipment_id uuid NOT NULL,
    
    -- البيانات المالية
    collected_amount numeric DEFAULT 0 CHECK (collected_amount >= 0),
    delivery_fee numeric DEFAULT 0 CHECK (delivery_fee >= 0),
    commission numeric DEFAULT 0 CHECK (commission >= 0),
    net_amount numeric GENERATED ALWAYS AS (collected_amount - delivery_fee - commission) STORED,
    
    -- الحالة
    delivery_status text CHECK (delivery_status IN (
        'delivered', 'returned', 'failed', 'pending'
    )),
    delivery_date date,
    
    -- العملة
    currency_id uuid REFERENCES public.currencies(id) ON DELETE SET NULL,
    
    -- ملاحظات
    notes text,
    
    -- التواريخ
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    
    -- القيود
    UNIQUE(settlement_id, shipment_id)
);

-- ============================================================================
-- 📊 الفهارس
-- ============================================================================
CREATE INDEX idx_settlement_items_company_id ON public.settlement_items(company_id);
CREATE INDEX idx_settlement_items_settlement_id ON public.settlement_items(settlement_id);
CREATE INDEX idx_settlement_items_shipment_id ON public.settlement_items(shipment_id);

-- ============================================================================
-- 🔄 Trigger
-- ============================================================================
CREATE TRIGGER trg_settlement_items_updated_at
    BEFORE UPDATE ON public.settlement_items
    FOR EACH ROW
    EXECUTE FUNCTION update_updated_at();

CREATE TABLE public.delivery_zones (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    branch_id uuid REFERENCES public.branches(id) ON DELETE SET NULL,
    
    -- بيانات المنطقة
    zone_code text NOT NULL,
    zone_name text NOT NULL,
    zone_name_en text,
    description text,
    
    -- الموقع الجغرافي
    country_id uuid REFERENCES public.countries(id) ON DELETE SET NULL,
    state text,
    city text,
    districts jsonb DEFAULT '[]'::jsonb,
    
    -- الحدود الجغرافية (GeoJSON)
    boundaries jsonb,
    center_latitude numeric(10, 6),
    center_longitude numeric(10, 6),
    radius_km numeric DEFAULT 0 CHECK (radius_km >= 0),
    
    -- التسعير
    base_delivery_fee numeric DEFAULT 0 CHECK (base_delivery_fee >= 0),
    additional_km_fee numeric DEFAULT 0 CHECK (additional_km_fee >= 0),
    currency_id uuid REFERENCES public.currencies(id) ON DELETE SET NULL,
    
    -- أوقات التوصيل
    delivery_time_hours integer DEFAULT 24 CHECK (delivery_time_hours > 0),
    express_delivery_time_hours integer,
    same_day_delivery boolean DEFAULT false,
    
    -- التغطية
    is_active boolean DEFAULT true,
    coverage_start_date date,
    coverage_end_date date,
    
    -- المندوبين المسؤولين
    assigned_representatives jsonb DEFAULT '[]'::jsonb,
    
    -- الترتيب
    sort_order integer DEFAULT 0,
    
    -- ملاحظات
    notes text,
    
    -- التواريخ
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    
    -- القيود
    UNIQUE(company_id, zone_code)
);

-- ============================================================================
-- 📊 الفهارس
-- ============================================================================
CREATE INDEX idx_delivery_zones_company_id ON public.delivery_zones(company_id);
CREATE INDEX idx_delivery_zones_branch_id ON public.delivery_zones(branch_id);
CREATE INDEX idx_delivery_zones_zone_code ON public.delivery_zones(zone_code);
CREATE INDEX idx_delivery_zones_city ON public.delivery_zones(city);
CREATE INDEX idx_delivery_zones_active ON public.delivery_zones(is_active) WHERE is_active = true;
CREATE INDEX idx_delivery_zones_location ON public.delivery_zones (center_latitude, center_longitude)
    WHERE center_latitude IS NOT NULL AND center_longitude IS NOT NULL;

-- ============================================================================
-- 🔄 Trigger
-- ============================================================================
CREATE TRIGGER trg_delivery_zones_updated_at
    BEFORE UPDATE ON public.delivery_zones
    FOR EACH ROW
    EXECUTE FUNCTION update_updated_at();

CREATE TABLE public.service_types (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    
    -- بيانات الخدمة
    service_code text NOT NULL,
    service_name text NOT NULL,
    service_name_en text,
    description text,
    
    -- التصنيف
    category text CHECK (category IN (
        'standard', 'express', 'same_day', 'scheduled', 'bulk', 'fragile', 'special'
    )),
    
    -- المواصفات
    max_weight_kg numeric DEFAULT 0 CHECK (max_weight_kg >= 0),
    max_dimensions jsonb,  -- {length, width, height}
    delivery_time_hours integer DEFAULT 24,
    
    -- التسعير
    base_price numeric DEFAULT 0 CHECK (base_price >= 0),
    price_per_kg numeric DEFAULT 0 CHECK (price_per_kg >= 0),
    price_per_km numeric DEFAULT 0 CHECK (price_per_km >= 0),
    minimum_charge numeric DEFAULT 0 CHECK (minimum_charge >= 0),
    currency_id uuid REFERENCES public.currencies(id) ON DELETE SET NULL,
    
    -- الميزات
    tracking_enabled boolean DEFAULT true,
    insurance_included boolean DEFAULT false,
    signature_required boolean DEFAULT false,
    cash_on_delivery boolean DEFAULT true,
    
    -- الحالة
    is_active boolean DEFAULT true,
    
    -- الترتيب
    sort_order integer DEFAULT 0,
    
    -- ملاحظات
    notes text,
    
    -- التواريخ
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    
    -- القيود
    UNIQUE(company_id, service_code)
);

-- ============================================================================
-- 📊 الفهارس
-- ============================================================================
CREATE INDEX idx_service_types_company_id ON public.service_types(company_id);
CREATE INDEX idx_service_types_service_code ON public.service_types(service_code);
CREATE INDEX idx_service_types_category ON public.service_types(category);
CREATE INDEX idx_service_types_active ON public.service_types(is_active) WHERE is_active = true;

-- ============================================================================
-- 🔄 Trigger
-- ============================================================================
CREATE TRIGGER trg_service_types_updated_at
    BEFORE UPDATE ON public.service_types
    FOR EACH ROW
    EXECUTE FUNCTION update_updated_at();

CREATE TABLE public.pricing_rules (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    
    -- اسم القاعدة
    rule_name text NOT NULL,
    description text,
    
    -- الشروط
    service_type_id uuid REFERENCES public.service_types(id) ON DELETE SET NULL,
    zone_id uuid REFERENCES public.delivery_zones(id) ON DELETE SET NULL,
    merchant_id uuid REFERENCES public.merchants(id) ON DELETE SET NULL,
    
    -- الوزن
    min_weight numeric,
    max_weight numeric,
    
    -- المسافة
    min_distance_km numeric,
    max_distance_km numeric,
    
    -- الوقت
    applicable_days jsonb DEFAULT '[]'::jsonb,  -- ["mon", "tue", ...]
    applicable_hours jsonb,  -- {start: "09:00", end: "17:00"}
    
    -- السعر
    pricing_type text NOT NULL CHECK (pricing_type IN (
        'fixed', 'per_kg', 'per_km', 'tiered', 'percentage'
    )),
    base_price numeric DEFAULT 0 CHECK (base_price >= 0),
    additional_price numeric DEFAULT 0 CHECK (additional_price >= 0),
    currency_id uuid REFERENCES public.currencies(id) ON DELETE SET NULL,
    
    -- الخصومات
    discount_type text CHECK (discount_type IN ('percentage', 'fixed', 'none')),
    discount_value numeric DEFAULT 0 CHECK (discount_value >= 0),
    
    -- الأولوية
    priority integer DEFAULT 0,
    
    -- الحالة
    is_active boolean DEFAULT true,
    valid_from date,
    valid_until date,
    
    -- ملاحظات
    notes text,
    
    -- التواريخ
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now()
);

-- ============================================================================
-- 📊 الفهارس
-- ============================================================================
CREATE INDEX idx_pricing_rules_company_id ON public.pricing_rules(company_id);
CREATE INDEX idx_pricing_rules_service_type_id ON public.pricing_rules(service_type_id);
CREATE INDEX idx_pricing_rules_zone_id ON public.pricing_rules(zone_id);
CREATE INDEX idx_pricing_rules_merchant_id ON public.pricing_rules(merchant_id);
CREATE INDEX idx_pricing_rules_active ON public.pricing_rules(is_active) WHERE is_active = true;
CREATE INDEX idx_pricing_rules_priority ON public.pricing_rules(priority DESC);

-- ============================================================================
-- 🔄 Trigger
-- ============================================================================
CREATE TRIGGER trg_pricing_rules_updated_at
    BEFORE UPDATE ON public.pricing_rules
    FOR EACH ROW
    EXECUTE FUNCTION update_updated_at();

CREATE TABLE public.returns (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    shipment_id uuid NOT NULL,
    branch_id uuid REFERENCES public.branches(id) ON DELETE SET NULL,
    
    -- بيانات المرتجع
    return_number text NOT NULL,
    return_date date NOT NULL DEFAULT CURRENT_DATE,
    
    -- السبب
    return_reason text NOT NULL CHECK (return_reason IN (
        'customer_rejection', 'wrong_address', 'not_available', 'damaged',
        'wrong_item', 'changed_mind', 'payment_refused', 'other'
    )),
    reason_description text,
    
    -- الحالة
    status text DEFAULT 'initiated' CHECK (status IN (
        'initiated', 'in_transit', 'at_facility', 'returned_to_sender', 'completed', 'cancelled'
    )),
    
    -- المندوب
    returned_by uuid REFERENCES public.representatives(id) ON DELETE SET NULL,
    return_date_actual date,
    
    -- التسليم للمرسل
    delivered_to_sender boolean DEFAULT false,
    delivered_to_sender_date date,
    delivered_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    
    -- الرسوم
    return_fee numeric DEFAULT 0 CHECK (return_fee >= 0),
    restocking_fee numeric DEFAULT 0 CHECK (restocking_fee >= 0),
    total_charges numeric GENERATED ALWAYS AS (return_fee + restocking_fee) STORED,
    
    -- المستندات
    photos jsonb DEFAULT '[]'::jsonb,
    notes text,
    
    -- التواريخ
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    
    -- القيود
    UNIQUE(company_id, return_number)
);

-- ============================================================================
-- 📊 الفهارس
-- ============================================================================
CREATE INDEX idx_returns_company_id ON public.returns(company_id);
CREATE INDEX idx_returns_shipment_id ON public.returns(shipment_id);
CREATE INDEX idx_returns_branch_id ON public.returns(branch_id);
CREATE INDEX idx_returns_return_date ON public.returns(return_date);
CREATE INDEX idx_returns_status ON public.returns(status);
CREATE INDEX idx_returns_reason ON public.returns(return_reason);

-- ============================================================================
-- 🔄 Trigger
-- ============================================================================
CREATE TRIGGER trg_returns_updated_at
    BEFORE UPDATE ON public.returns
    FOR EACH ROW
    EXECUTE FUNCTION update_updated_at();

CREATE TABLE public.devices (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    
    -- بيانات الجهاز
    device_type text NOT NULL CHECK (device_type IN (
        'mobile', 'tablet', 'scanner', 'printer', 'pos_terminal', 'other'
    )),
    device_name text NOT NULL,
    device_model text,
    serial_number text UNIQUE,
    imei text,
    mac_address text,
    
    -- المواصفات
    os_type text,
    os_version text,
    app_version text,
    
    -- الحالة
    status text DEFAULT 'available' CHECK (status IN (
        'available', 'assigned', 'in_use', 'maintenance', 'retired', 'lost'
    )),
    is_active boolean DEFAULT true,
    
    -- التخصيص الحالي
    assigned_to uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    assigned_at timestamp with time zone,
    assigned_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    
    -- الموقع
    last_known_location jsonb,
    last_seen_at timestamp with time zone,
    
    -- الصيانة
    last_maintenance_date date,
    next_maintenance_date date,
    maintenance_notes text,
    
    -- الشراء
    purchase_date date,
    purchase_price numeric CHECK (purchase_price >= 0),
    warranty_expiry_date date,
    supplier text,
    
    -- ملاحظات
    notes text,
    
    -- التواريخ
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now()
);

-- ============================================================================
-- 📊 الفهارس
-- ============================================================================
CREATE INDEX idx_devices_company_id ON public.devices(company_id);
CREATE INDEX idx_devices_device_type ON public.devices(device_type);
CREATE INDEX idx_devices_serial_number ON public.devices(serial_number);
CREATE INDEX idx_devices_status ON public.devices(status);
CREATE INDEX idx_devices_assigned_to ON public.devices(assigned_to) WHERE assigned_to IS NOT NULL;
CREATE INDEX idx_devices_active ON public.devices(is_active) WHERE is_active = true;

-- ============================================================================
-- 🔄 Trigger
-- ============================================================================
CREATE TRIGGER trg_devices_updated_at
    BEFORE UPDATE ON public.devices
    FOR EACH ROW
    EXECUTE FUNCTION update_updated_at();

CREATE TABLE public.orders (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    branch_id uuid REFERENCES public.branches(id) ON DELETE SET NULL,
    
    -- بيانات الطلب
    order_number text NOT NULL,
    order_date date NOT NULL DEFAULT CURRENT_DATE,
    
    -- العميل والتاجر
    merchant_id uuid REFERENCES public.merchants(id) ON DELETE SET NULL,
    customer_name text NOT NULL,
    customer_phone text NOT NULL,
    customer_phone_2 text,
    customer_email text,
    
    -- عنوان التسليم
    delivery_address text NOT NULL,
    delivery_city text,
    delivery_state text,
    delivery_country_id uuid REFERENCES public.countries(id) ON DELETE SET NULL,
    delivery_zone_id uuid REFERENCES public.delivery_zones(id) ON DELETE SET NULL,
    delivery_latitude numeric(10, 6),
    delivery_longitude numeric(10, 6),
    
    -- تفاصيل الطلب
    items jsonb DEFAULT '[]'::jsonb,
    total_items integer DEFAULT 0 CHECK (total_items >= 0),
    subtotal numeric DEFAULT 0 CHECK (subtotal >= 0),
    
    -- الخدمة
    service_type_id uuid REFERENCES public.service_types(id) ON DELETE SET NULL,
    
    -- الشحن والتوصيل
    delivery_fee numeric DEFAULT 0 CHECK (delivery_fee >= 0),
    tax_amount numeric DEFAULT 0 CHECK (tax_amount >= 0),
    discount_amount numeric DEFAULT 0 CHECK (discount_amount >= 0),
    total_amount numeric GENERATED ALWAYS AS (subtotal + delivery_fee + tax_amount - discount_amount) STORED,
    
    -- الدفع
    payment_method text NOT NULL CHECK (payment_method IN (
        'cash_on_delivery', 'prepaid', 'credit_card', 'bank_transfer', 'wallet'
    )),
    payment_status text DEFAULT 'pending' CHECK (payment_status IN (
        'pending', 'paid', 'failed', 'refunded', 'cancelled'
    )),
    
    -- الشحنة المرتبطة
    shipment_id uuid,
    
    -- الحالة
    status text DEFAULT 'pending' CHECK (status IN (
        'pending', 'confirmed', 'processing', 'shipped', 'delivered', 'cancelled', 'returned'
    )),
    
    -- المواعيد
    expected_delivery_date date,
    actual_delivery_date date,
    
    -- ملاحظات
    customer_notes text,
    admin_notes text,
    
    -- العملة
    currency_id uuid REFERENCES public.currencies(id) ON DELETE SET NULL,
    
    -- التواريخ
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    
    -- القيود
    UNIQUE(company_id, order_number)
);

-- ============================================================================
-- 📊 الفهارس
-- ============================================================================
CREATE INDEX idx_orders_company_id ON public.orders(company_id);
CREATE INDEX idx_orders_branch_id ON public.orders(branch_id);
CREATE INDEX idx_orders_merchant_id ON public.orders(merchant_id);
CREATE INDEX idx_orders_order_number ON public.orders(order_number);
CREATE INDEX idx_orders_order_date ON public.orders(order_date);
CREATE INDEX idx_orders_status ON public.orders(status);
CREATE INDEX idx_orders_payment_status ON public.orders(payment_status);
CREATE INDEX idx_orders_shipment_id ON public.orders(shipment_id) WHERE shipment_id IS NOT NULL;
CREATE INDEX idx_orders_customer_phone ON public.orders(customer_phone);

-- ============================================================================
-- 🔄 Trigger
-- ============================================================================
CREATE TRIGGER trg_orders_updated_at
    BEFORE UPDATE ON public.orders
    FOR EACH ROW
    EXECUTE FUNCTION update_updated_at();

CREATE TABLE public.shipment_history (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    shipment_id uuid NOT NULL,
    
    -- التغيير
    action_type text NOT NULL CHECK (action_type IN (
        'created', 'updated', 'status_changed', 'assigned', 'transferred',
        'delivered', 'returned', 'cancelled', 'note_added'
    )),
    action_description text NOT NULL,
    
    -- القيم
    old_values jsonb,
    new_values jsonb,
    
    -- المستخدم
    performed_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    performed_by_name text,
    
    -- الموقع
    ip_address text,
    user_agent text,
    
    -- التواريخ
    created_at timestamp with time zone DEFAULT now()
);

-- ============================================================================
-- 📊 الفهارس
-- ============================================================================
CREATE INDEX idx_shipment_history_company_id ON public.shipment_history(company_id);
CREATE INDEX idx_shipment_history_shipment_id ON public.shipment_history(shipment_id);
CREATE INDEX idx_shipment_history_action_type ON public.shipment_history(action_type);
CREATE INDEX idx_shipment_history_created_at ON public.shipment_history(created_at DESC);
CREATE INDEX idx_shipment_history_performed_by ON public.shipment_history(performed_by);


-- ████████████████████████████████████████████████████████████████████████████
-- القسم الثاني: الجداول المكمّلة (أُضيفت لإكمال النظام)
-- ████████████████████████████████████████████████████████████████████████████

-- ============================================================================
-- 🗺️ 2.0 المناطق والمدن (كانت مُشاراً إليها في جدول التجار دون وجودها)
-- ============================================================================
CREATE TABLE public.states (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    country_id uuid NOT NULL REFERENCES public.countries(id) ON DELETE CASCADE,
    code text,
    name_ar text NOT NULL,
    name_en text,
    is_active boolean DEFAULT true,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    UNIQUE(country_id, name_ar)
);

CREATE TABLE public.cities (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    country_id uuid NOT NULL REFERENCES public.countries(id) ON DELETE CASCADE,
    state_id uuid REFERENCES public.states(id) ON DELETE SET NULL,
    name_ar text NOT NULL,
    name_en text,
    latitude numeric(10, 6),
    longitude numeric(10, 6),
    is_active boolean DEFAULT true,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    UNIQUE(country_id, name_ar)
);

ALTER TABLE public.merchants
    ADD CONSTRAINT fk_merchants_state FOREIGN KEY (state_id) REFERENCES public.states(id) ON DELETE SET NULL,
    ADD CONSTRAINT fk_merchants_city FOREIGN KEY (city_id) REFERENCES public.cities(id) ON DELETE SET NULL;

-- ============================================================================
-- 🧩 2.1 الاشتراكات وإعدادات الشركة
-- ============================================================================
CREATE TABLE public.subscription_plans (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    code text UNIQUE NOT NULL,
    name_ar text NOT NULL,
    name_en text NOT NULL,
    description text,
    price_monthly numeric DEFAULT 0 CHECK (price_monthly >= 0),
    price_yearly numeric DEFAULT 0 CHECK (price_yearly >= 0),
    currency_id uuid REFERENCES public.currencies(id) ON DELETE SET NULL,
    max_employees integer,
    max_branches integer,
    max_representatives integer,
    max_shipments_per_month integer,
    included_modules jsonb DEFAULT '[]'::jsonb,
    features jsonb DEFAULT '{}'::jsonb,
    sort_order integer DEFAULT 0,
    is_active boolean DEFAULT true,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now()
);

CREATE TABLE public.company_subscriptions (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    plan_id uuid NOT NULL REFERENCES public.subscription_plans(id) ON DELETE RESTRICT,
    billing_cycle text NOT NULL DEFAULT 'monthly' CHECK (billing_cycle IN ('monthly', 'yearly')),
    status text NOT NULL DEFAULT 'active'
        CHECK (status IN ('trial', 'active', 'past_due', 'cancelled', 'expired')),
    starts_at timestamp with time zone NOT NULL DEFAULT now(),
    ends_at timestamp with time zone,
    trial_ends_at timestamp with time zone,
    cancelled_at timestamp with time zone,
    amount numeric DEFAULT 0 CHECK (amount >= 0),
    currency_id uuid REFERENCES public.currencies(id) ON DELETE SET NULL,
    payment_reference text,
    auto_renew boolean DEFAULT true,
    notes text,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    CHECK (ends_at IS NULL OR ends_at > starts_at)
);
-- اشتراك فعّال واحد فقط لكل شركة
CREATE UNIQUE INDEX uq_company_subscriptions_one_active
    ON public.company_subscriptions(company_id) WHERE status IN ('trial', 'active');

CREATE TABLE public.company_settings (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    category text NOT NULL DEFAULT 'general',
    setting_key text NOT NULL,
    setting_value jsonb NOT NULL DEFAULT '{}'::jsonb,
    description text,
    updated_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    UNIQUE(company_id, setting_key)
);

-- تسلسل الأرقام (رقم الشحنة، المانيفست، التسوية، الفاتورة...)
CREATE TABLE public.number_sequences (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    sequence_key text NOT NULL,
    prefix text DEFAULT '',
    padding integer NOT NULL DEFAULT 6 CHECK (padding BETWEEN 1 AND 12),
    current_value bigint NOT NULL DEFAULT 0 CHECK (current_value >= 0),
    include_year boolean DEFAULT true,
    last_reset_year integer,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    UNIQUE(company_id, sequence_key)
);

-- ============================================================================
-- 🔐 2.2 الأمان والجلسات
-- ============================================================================
CREATE TABLE public.user_sessions (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
    refresh_token_hash text NOT NULL UNIQUE,
    user_device_id uuid,  -- يُربط لاحقاً بجدول user_devices
    ip_address inet,
    user_agent text,
    last_used_at timestamp with time zone DEFAULT now(),
    expires_at timestamp with time zone NOT NULL,
    revoked_at timestamp with time zone,
    revoked_reason text,
    created_at timestamp with time zone DEFAULT now()
);

CREATE TABLE public.login_history (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid REFERENCES public.companies(id) ON DELETE CASCADE,
    profile_id uuid REFERENCES public.profiles(id) ON DELETE CASCADE,
    email text,
    success boolean NOT NULL,
    failure_reason text,
    ip_address inet,
    user_agent text,
    platform text,
    location jsonb,
    created_at timestamp with time zone DEFAULT now()
);

CREATE TABLE public.verification_codes (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid REFERENCES public.companies(id) ON DELETE CASCADE,
    profile_id uuid REFERENCES public.profiles(id) ON DELETE CASCADE,
    purpose text NOT NULL CHECK (purpose IN (
        'password_reset', 'email_verification', 'phone_verification',
        'two_factor', 'delivery_otp', 'login_otp'
    )),
    destination text NOT NULL,
    code_hash text NOT NULL,
    attempts integer NOT NULL DEFAULT 0 CHECK (attempts >= 0),
    max_attempts integer NOT NULL DEFAULT 5,
    expires_at timestamp with time zone NOT NULL,
    used_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now()
);

CREATE TABLE public.api_keys (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    merchant_id uuid REFERENCES public.merchants(id) ON DELETE CASCADE,
    name text NOT NULL,
    key_prefix text NOT NULL,
    key_hash text NOT NULL UNIQUE,
    scopes jsonb DEFAULT '[]'::jsonb,
    rate_limit_per_minute integer DEFAULT 60 CHECK (rate_limit_per_minute > 0),
    allowed_ips jsonb DEFAULT '[]'::jsonb,
    last_used_at timestamp with time zone,
    expires_at timestamp with time zone,
    is_active boolean DEFAULT true,
    created_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now()
);

CREATE TABLE public.webhooks (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    merchant_id uuid REFERENCES public.merchants(id) ON DELETE CASCADE,
    name text NOT NULL,
    url text NOT NULL CHECK (url ~* '^https://'),
    secret_hash text,
    events jsonb NOT NULL DEFAULT '[]'::jsonb,
    is_active boolean DEFAULT true,
    failure_count integer DEFAULT 0 CHECK (failure_count >= 0),
    last_triggered_at timestamp with time zone,
    created_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now()
);

CREATE TABLE public.webhook_deliveries (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    webhook_id uuid NOT NULL REFERENCES public.webhooks(id) ON DELETE CASCADE,
    event_key text NOT NULL,
    payload jsonb NOT NULL,
    status text NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'sent', 'failed')),
    response_code integer,
    response_body text,
    attempts integer NOT NULL DEFAULT 0 CHECK (attempts >= 0),
    next_retry_at timestamp with time zone,
    sent_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now()
);

-- سجل التدقيق (من فعل ماذا ومتى)
CREATE TABLE public.audit_logs (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid REFERENCES public.companies(id) ON DELETE CASCADE,
    profile_id uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    action text NOT NULL CHECK (action IN (
        'insert', 'update', 'delete', 'login', 'logout', 'export', 'import',
        'approve', 'reject', 'permission_change', 'other'
    )),
    table_name text,
    record_id uuid,
    old_values jsonb,
    new_values jsonb,
    changed_fields text[],
    ip_address inet,
    user_agent text,
    created_at timestamp with time zone DEFAULT now()
);

-- المرفقات العامة لأي سجل في النظام
CREATE TABLE public.attachments (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    entity_type text NOT NULL,
    entity_id uuid NOT NULL,
    file_name text NOT NULL,
    file_url text NOT NULL,
    mime_type text,
    file_size_bytes bigint CHECK (file_size_bytes >= 0),
    category text,
    uploaded_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    created_at timestamp with time zone DEFAULT now()
);
CREATE INDEX idx_attachments_entity ON public.attachments(entity_type, entity_id);

-- ============================================================================
-- 🛡️ 2.3 الأدوار والصلاحيات (RBAC مرن)
-- ============================================================================
-- كتالوج الصلاحيات (عام لكل النظام)
CREATE TABLE public.permissions (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    resource text NOT NULL,          -- المورد: employees, shipments ...
    action text NOT NULL,            -- الإجراء الدقيق: view, create, view_salary ...
    description text,                -- وصف عربي
    resource_group text NOT NULL,    -- مجموعة المورد (لتجميع الواجهة)
    action_type text NOT NULL CHECK (action_type IN (
        'view', 'create', 'update', 'delete', 'export', 'import',
        'approve', 'print', 'assign', 'manage'
    )),
    name_ar text NOT NULL,
    name_en text NOT NULL,
    module text NOT NULL,            -- core, hr, payroll, recruitment, operations, fleet, finance, system ...
    is_sensitive boolean DEFAULT false,
    sort_order integer DEFAULT 0,
    is_active boolean DEFAULT true,
    created_at timestamp with time zone DEFAULT now(),
    UNIQUE(resource, action)
);
CREATE INDEX idx_permissions_module ON public.permissions(module);

CREATE TABLE public.roles (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    code text NOT NULL,
    name_ar text NOT NULL,
    name_en text,
    description text,
    level integer NOT NULL DEFAULT 10 CHECK (level >= 0),  -- كلما زاد الرقم زادت السلطة
    is_system boolean DEFAULT false,   -- الأدوار الأساسية لا تُحذف
    is_default boolean DEFAULT false,
    is_active boolean DEFAULT true,
    created_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    UNIQUE(company_id, code)
);

CREATE TABLE public.role_permissions (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    role_id uuid NOT NULL REFERENCES public.roles(id) ON DELETE CASCADE,
    permission_id uuid NOT NULL REFERENCES public.permissions(id) ON DELETE CASCADE,
    -- نطاق البيانات: الكل / الفرع / القسم / الفريق / سجلاته فقط
    data_scope text NOT NULL DEFAULT 'all'
        CHECK (data_scope IN ('all', 'branch', 'department', 'team', 'own')),
    granted_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    created_at timestamp with time zone DEFAULT now(),
    UNIQUE(role_id, permission_id)
);

CREATE TABLE public.user_roles (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
    role_id uuid NOT NULL REFERENCES public.roles(id) ON DELETE CASCADE,
    branch_id uuid REFERENCES public.branches(id) ON DELETE CASCADE,  -- اختياري: الدور على فرع محدد
    assigned_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    starts_at timestamp with time zone DEFAULT now(),
    expires_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now(),
    CHECK (expires_at IS NULL OR expires_at > starts_at)
);
CREATE UNIQUE INDEX uq_user_roles ON public.user_roles
    (profile_id, role_id, COALESCE(branch_id, '00000000-0000-0000-0000-000000000000'::uuid));

-- استثناءات على مستوى المستخدم (منح أو منع صلاحية بعينها)
CREATE TABLE public.user_permissions (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
    permission_id uuid NOT NULL REFERENCES public.permissions(id) ON DELETE CASCADE,
    effect text NOT NULL DEFAULT 'grant' CHECK (effect IN ('grant', 'deny')),
    data_scope text NOT NULL DEFAULT 'all'
        CHECK (data_scope IN ('all', 'branch', 'department', 'team', 'own')),
    reason text,
    granted_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    expires_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now(),
    UNIQUE(profile_id, permission_id)
);

-- ============================================================================
-- 👔 2.4 الموارد البشرية: المسميات والورديات والحضور
-- ============================================================================
CREATE TABLE public.job_titles (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    department_id uuid REFERENCES public.departments(id) ON DELETE SET NULL,
    grade_id uuid REFERENCES public.grades(id) ON DELETE SET NULL,
    code text NOT NULL,
    title_ar text NOT NULL,
    title_en text,
    description text,
    is_active boolean DEFAULT true,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    UNIQUE(company_id, code)
);

CREATE TABLE public.work_shifts (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    branch_id uuid REFERENCES public.branches(id) ON DELETE SET NULL,
    code text NOT NULL,
    name_ar text NOT NULL,
    name_en text,
    start_time time NOT NULL,
    end_time time NOT NULL,
    crosses_midnight boolean DEFAULT false,
    break_minutes integer DEFAULT 0 CHECK (break_minutes >= 0),
    grace_in_minutes integer DEFAULT 10 CHECK (grace_in_minutes >= 0),
    grace_out_minutes integer DEFAULT 0 CHECK (grace_out_minutes >= 0),
    required_hours numeric DEFAULT 8 CHECK (required_hours > 0),
    working_days jsonb DEFAULT '["sun","mon","tue","wed","thu"]'::jsonb,
    is_flexible boolean DEFAULT false,
    overtime_after_minutes integer DEFAULT 0 CHECK (overtime_after_minutes >= 0),
    color text DEFAULT '#3B82F6',
    is_active boolean DEFAULT true,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    UNIQUE(company_id, code)
);

CREATE TABLE public.employee_shift_assignments (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    employee_id uuid NOT NULL REFERENCES public.employees(id) ON DELETE CASCADE,
    shift_id uuid NOT NULL REFERENCES public.work_shifts(id) ON DELETE CASCADE,
    start_date date NOT NULL,
    end_date date,
    assigned_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    notes text,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    CHECK (end_date IS NULL OR end_date >= start_date),
    -- منع تداخل ورديتين لنفس الموظف في نفس الفترة
    EXCLUDE USING gist (
        employee_id WITH =,
        daterange(start_date, COALESCE(end_date, 'infinity'::date), '[]') WITH &&
    )
);

-- مواقع البصمة المسموحة (سياج جغرافي)
CREATE TABLE public.attendance_locations (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    branch_id uuid REFERENCES public.branches(id) ON DELETE CASCADE,
    name text NOT NULL,
    latitude numeric(10, 6) NOT NULL CHECK (latitude BETWEEN -90 AND 90),
    longitude numeric(10, 6) NOT NULL CHECK (longitude BETWEEN -180 AND 180),
    radius_meters integer NOT NULL DEFAULT 100 CHECK (radius_meters > 0),
    allowed_wifi_ssids jsonb DEFAULT '[]'::jsonb,
    is_active boolean DEFAULT true,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now()
);

CREATE TABLE public.attendance_records (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    employee_id uuid NOT NULL REFERENCES public.employees(id) ON DELETE CASCADE,
    branch_id uuid REFERENCES public.branches(id) ON DELETE SET NULL,
    shift_id uuid REFERENCES public.work_shifts(id) ON DELETE SET NULL,
    attendance_date date NOT NULL,
    check_in_at timestamp with time zone,
    check_out_at timestamp with time zone,
    check_in_method text CHECK (check_in_method IN (
        'mobile_gps', 'biometric', 'qr_code', 'web', 'manual', 'face_id', 'nfc'
    )),
    check_out_method text CHECK (check_out_method IN (
        'mobile_gps', 'biometric', 'qr_code', 'web', 'manual', 'face_id', 'nfc', 'auto'
    )),
    check_in_latitude numeric(10, 6),
    check_in_longitude numeric(10, 6),
    check_out_latitude numeric(10, 6),
    check_out_longitude numeric(10, 6),
    check_in_location_id uuid REFERENCES public.attendance_locations(id) ON DELETE SET NULL,
    check_out_location_id uuid REFERENCES public.attendance_locations(id) ON DELETE SET NULL,
    check_in_photo_url text,
    check_out_photo_url text,
    check_in_device_id uuid REFERENCES public.devices(id) ON DELETE SET NULL,
    is_outside_geofence boolean DEFAULT false,
    status text NOT NULL DEFAULT 'present' CHECK (status IN (
        'present', 'late', 'absent', 'half_day', 'on_leave', 'holiday',
        'weekend', 'remote', 'mission', 'incomplete'
    )),
    late_minutes integer DEFAULT 0 CHECK (late_minutes >= 0),
    early_leave_minutes integer DEFAULT 0 CHECK (early_leave_minutes >= 0),
    break_minutes integer DEFAULT 0 CHECK (break_minutes >= 0),
    overtime_minutes integer DEFAULT 0 CHECK (overtime_minutes >= 0),
    worked_minutes integer GENERATED ALWAYS AS (
        CASE WHEN check_in_at IS NOT NULL AND check_out_at IS NOT NULL
             THEN GREATEST((EXTRACT(EPOCH FROM (check_out_at - check_in_at)) / 60)::integer - break_minutes, 0)
             ELSE 0 END
    ) STORED,
    leave_request_id uuid REFERENCES public.leave_requests(id) ON DELETE SET NULL,
    approval_status text NOT NULL DEFAULT 'pending'
        CHECK (approval_status IN ('pending', 'approved', 'rejected')),
    approved_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    approved_at timestamp with time zone,
    is_manual boolean DEFAULT false,
    recorded_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    notes text,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    UNIQUE(employee_id, attendance_date),
    CHECK (check_out_at IS NULL OR check_in_at IS NULL OR check_out_at >= check_in_at)
);
CREATE INDEX idx_attendance_records_company_date ON public.attendance_records(company_id, attendance_date);
CREATE INDEX idx_attendance_records_status ON public.attendance_records(status);

CREATE TABLE public.attendance_breaks (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    attendance_record_id uuid NOT NULL REFERENCES public.attendance_records(id) ON DELETE CASCADE,
    break_type text DEFAULT 'rest' CHECK (break_type IN ('rest', 'prayer', 'meal', 'personal', 'other')),
    started_at timestamp with time zone NOT NULL,
    ended_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now(),
    CHECK (ended_at IS NULL OR ended_at >= started_at)
);

-- طلبات تصحيح الحضور
CREATE TABLE public.attendance_corrections (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    employee_id uuid NOT NULL REFERENCES public.employees(id) ON DELETE CASCADE,
    attendance_record_id uuid REFERENCES public.attendance_records(id) ON DELETE CASCADE,
    attendance_date date NOT NULL,
    requested_check_in_at timestamp with time zone,
    requested_check_out_at timestamp with time zone,
    reason text NOT NULL,
    status text NOT NULL DEFAULT 'pending'
        CHECK (status IN ('pending', 'approved', 'rejected', 'cancelled')),
    reviewed_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    reviewed_at timestamp with time zone,
    review_notes text,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now()
);

-- ============================================================================
-- 💰 2.5 مكونات الراتب والبدلات
-- ============================================================================
CREATE TABLE public.salary_components (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    code text NOT NULL,
    name_ar text NOT NULL,
    name_en text,
    component_type text NOT NULL CHECK (component_type IN ('earning', 'deduction')),
    calculation_type text NOT NULL DEFAULT 'fixed'
        CHECK (calculation_type IN ('fixed', 'percentage_of_basic', 'formula')),
    default_value numeric DEFAULT 0 CHECK (default_value >= 0),
    is_taxable boolean DEFAULT false,
    is_recurring boolean DEFAULT true,
    affects_end_of_service boolean DEFAULT false,
    is_active boolean DEFAULT true,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    UNIQUE(company_id, code)
);

CREATE TABLE public.employee_salary_components (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    employee_id uuid NOT NULL REFERENCES public.employees(id) ON DELETE CASCADE,
    component_id uuid NOT NULL REFERENCES public.salary_components(id) ON DELETE CASCADE,
    amount numeric NOT NULL CHECK (amount >= 0),
    currency_id uuid REFERENCES public.currencies(id) ON DELETE SET NULL,
    effective_from date NOT NULL DEFAULT CURRENT_DATE,
    effective_to date,
    notes text,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    CHECK (effective_to IS NULL OR effective_to >= effective_from)
);

-- تفصيل بنود قسيمة الراتب
CREATE TABLE public.salary_payment_items (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    salary_payment_id uuid NOT NULL REFERENCES public.salary_payments(id) ON DELETE CASCADE,
    component_id uuid REFERENCES public.salary_components(id) ON DELETE SET NULL,
    item_type text NOT NULL CHECK (item_type IN ('earning', 'deduction')),
    description text NOT NULL,
    amount numeric NOT NULL CHECK (amount >= 0),
    source_table text,
    source_id uuid,
    created_at timestamp with time zone DEFAULT now()
);

-- ============================================================================
-- 🧑‍🤝‍🧑 2.6 شؤون الموظفين
-- ============================================================================
CREATE TABLE public.employee_dependents (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    employee_id uuid NOT NULL REFERENCES public.employees(id) ON DELETE CASCADE,
    name text NOT NULL,
    relationship text NOT NULL CHECK (relationship IN ('spouse', 'son', 'daughter', 'father', 'mother', 'other')),
    date_of_birth date,
    national_id text,
    is_insured boolean DEFAULT false,
    notes text,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now()
);

-- العهد المسلّمة للموظف (جوال، مركبة، زي...)
CREATE TABLE public.employee_assets (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    employee_id uuid NOT NULL REFERENCES public.employees(id) ON DELETE CASCADE,
    device_id uuid REFERENCES public.devices(id) ON DELETE SET NULL,
    asset_type text NOT NULL CHECK (asset_type IN (
        'device', 'vehicle', 'uniform', 'sim_card', 'tools', 'cash_float', 'keys', 'other'
    )),
    asset_name text NOT NULL,
    serial_number text,
    asset_value numeric DEFAULT 0 CHECK (asset_value >= 0),
    handed_over_at date NOT NULL DEFAULT CURRENT_DATE,
    handed_over_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    returned_at date,
    received_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    condition_on_handover text,
    condition_on_return text,
    status text NOT NULL DEFAULT 'in_custody'
        CHECK (status IN ('in_custody', 'returned', 'lost', 'damaged')),
    notes text,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    CHECK (returned_at IS NULL OR returned_at >= handed_over_at)
);

-- الإنذارات والجزاءات
CREATE TABLE public.disciplinary_actions (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    employee_id uuid NOT NULL REFERENCES public.employees(id) ON DELETE CASCADE,
    action_type text NOT NULL CHECK (action_type IN (
        'verbal_warning', 'written_warning', 'final_warning', 'suspension',
        'salary_deduction', 'demotion', 'termination'
    )),
    violation_date date NOT NULL,
    violation_description text NOT NULL,
    action_date date NOT NULL DEFAULT CURRENT_DATE,
    suspension_days integer CHECK (suspension_days >= 0),
    deduction_id uuid REFERENCES public.deductions(id) ON DELETE SET NULL,
    issued_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    employee_acknowledged boolean DEFAULT false,
    acknowledged_at timestamp with time zone,
    employee_response text,
    document_url text,
    status text NOT NULL DEFAULT 'active' CHECK (status IN ('active', 'appealed', 'revoked', 'expired')),
    expires_at date,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now()
);

CREATE TABLE public.performance_review_cycles (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    name text NOT NULL,
    period_start date NOT NULL,
    period_end date NOT NULL,
    criteria jsonb DEFAULT '[]'::jsonb,
    status text NOT NULL DEFAULT 'draft' CHECK (status IN ('draft', 'open', 'closed')),
    created_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    CHECK (period_end >= period_start)
);

CREATE TABLE public.performance_reviews (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    cycle_id uuid NOT NULL REFERENCES public.performance_review_cycles(id) ON DELETE CASCADE,
    employee_id uuid NOT NULL REFERENCES public.employees(id) ON DELETE CASCADE,
    reviewer_id uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    scores jsonb DEFAULT '{}'::jsonb,
    overall_score numeric(5, 2) CHECK (overall_score BETWEEN 0 AND 100),
    rating text CHECK (rating IN ('outstanding', 'exceeds', 'meets', 'below', 'unsatisfactory')),
    strengths text,
    improvements text,
    goals jsonb DEFAULT '[]'::jsonb,
    employee_comments text,
    status text NOT NULL DEFAULT 'draft'
        CHECK (status IN ('draft', 'submitted', 'acknowledged', 'approved')),
    submitted_at timestamp with time zone,
    approved_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    approved_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    UNIQUE(cycle_id, employee_id)
);

CREATE TABLE public.training_programs (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    title text NOT NULL,
    description text,
    trainer text,
    provider text,
    location text,
    is_online boolean DEFAULT false,
    start_date date,
    end_date date,
    duration_hours numeric CHECK (duration_hours >= 0),
    cost numeric DEFAULT 0 CHECK (cost >= 0),
    currency_id uuid REFERENCES public.currencies(id) ON DELETE SET NULL,
    max_participants integer CHECK (max_participants > 0),
    is_mandatory boolean DEFAULT false,
    status text NOT NULL DEFAULT 'planned'
        CHECK (status IN ('planned', 'ongoing', 'completed', 'cancelled')),
    created_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    CHECK (end_date IS NULL OR start_date IS NULL OR end_date >= start_date)
);

CREATE TABLE public.training_enrollments (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    program_id uuid NOT NULL REFERENCES public.training_programs(id) ON DELETE CASCADE,
    employee_id uuid NOT NULL REFERENCES public.employees(id) ON DELETE CASCADE,
    status text NOT NULL DEFAULT 'enrolled'
        CHECK (status IN ('enrolled', 'attending', 'completed', 'failed', 'withdrawn')),
    score numeric(5, 2) CHECK (score BETWEEN 0 AND 100),
    certificate_url text,
    completed_at date,
    feedback text,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    UNIQUE(program_id, employee_id)
);

-- مستحقات نهاية الخدمة
CREATE TABLE public.end_of_service_settlements (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    employee_id uuid NOT NULL REFERENCES public.employees(id) ON DELETE CASCADE,
    resignation_id uuid REFERENCES public.resignations(id) ON DELETE SET NULL,
    termination_id uuid REFERENCES public.termination_records(id) ON DELETE SET NULL,
    last_working_day date NOT NULL,
    service_years numeric(6, 2) NOT NULL CHECK (service_years >= 0),
    gratuity_amount numeric DEFAULT 0 CHECK (gratuity_amount >= 0),
    leave_encashment numeric DEFAULT 0 CHECK (leave_encashment >= 0),
    pending_salary numeric DEFAULT 0 CHECK (pending_salary >= 0),
    other_earnings numeric DEFAULT 0 CHECK (other_earnings >= 0),
    outstanding_advances numeric DEFAULT 0 CHECK (outstanding_advances >= 0),
    assets_deduction numeric DEFAULT 0 CHECK (assets_deduction >= 0),
    other_deductions numeric DEFAULT 0 CHECK (other_deductions >= 0),
    net_amount numeric GENERATED ALWAYS AS (
        gratuity_amount + leave_encashment + pending_salary + other_earnings
        - outstanding_advances - assets_deduction - other_deductions
    ) STORED,
    currency_id uuid REFERENCES public.currencies(id) ON DELETE SET NULL,
    status text NOT NULL DEFAULT 'draft'
        CHECK (status IN ('draft', 'approved', 'paid', 'cancelled')),
    approved_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    approved_at timestamp with time zone,
    paid_at timestamp with time zone,
    payment_reference text,
    notes text,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now()
);

-- ============================================================================
-- ✅ 2.7 مسارات الاعتماد (Workflow)
-- ============================================================================
CREATE TABLE public.approval_workflows (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    name text NOT NULL,
    request_type text NOT NULL CHECK (request_type IN (
        'leave_request', 'hourly_leave', 'advance_request', 'overtime_request',
        'expense', 'resignation', 'promotion', 'attendance_correction',
        'settlement', 'payroll_run', 'job_offer', 'other'
    )),
    department_id uuid REFERENCES public.departments(id) ON DELETE CASCADE,
    min_amount numeric,
    max_amount numeric,
    is_active boolean DEFAULT true,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now()
);

CREATE TABLE public.approval_workflow_steps (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    workflow_id uuid NOT NULL REFERENCES public.approval_workflows(id) ON DELETE CASCADE,
    step_order integer NOT NULL CHECK (step_order > 0),
    approver_type text NOT NULL CHECK (approver_type IN (
        'direct_manager', 'department_manager', 'branch_manager', 'role', 'specific_user'
    )),
    role_id uuid REFERENCES public.roles(id) ON DELETE CASCADE,
    approver_id uuid REFERENCES public.profiles(id) ON DELETE CASCADE,
    auto_approve_after_hours integer CHECK (auto_approve_after_hours > 0),
    created_at timestamp with time zone DEFAULT now(),
    UNIQUE(workflow_id, step_order),
    CHECK (approver_type <> 'role' OR role_id IS NOT NULL),
    CHECK (approver_type <> 'specific_user' OR approver_id IS NOT NULL)
);

CREATE TABLE public.approval_requests (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    workflow_id uuid REFERENCES public.approval_workflows(id) ON DELETE SET NULL,
    request_type text NOT NULL,
    entity_table text NOT NULL,
    entity_id uuid NOT NULL,
    requested_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    current_step integer NOT NULL DEFAULT 1,
    status text NOT NULL DEFAULT 'pending'
        CHECK (status IN ('pending', 'approved', 'rejected', 'cancelled')),
    completed_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    UNIQUE(entity_table, entity_id)
);

CREATE TABLE public.approval_actions (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    approval_request_id uuid NOT NULL REFERENCES public.approval_requests(id) ON DELETE CASCADE,
    step_order integer NOT NULL,
    approver_id uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    action text NOT NULL CHECK (action IN ('approved', 'rejected', 'returned', 'delegated')),
    comments text,
    acted_at timestamp with time zone DEFAULT now()
);

-- ============================================================================
-- 📣 2.8 التعاميم والمهام
-- ============================================================================
CREATE TABLE public.announcements (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    title text NOT NULL,
    body text NOT NULL,
    audience text NOT NULL DEFAULT 'all' CHECK (audience IN (
        'all', 'employees', 'representatives', 'merchants', 'branch', 'department', 'role'
    )),
    branch_id uuid REFERENCES public.branches(id) ON DELETE CASCADE,
    department_id uuid REFERENCES public.departments(id) ON DELETE CASCADE,
    role_id uuid REFERENCES public.roles(id) ON DELETE CASCADE,
    priority text NOT NULL DEFAULT 'normal' CHECK (priority IN ('low', 'normal', 'high', 'urgent')),
    attachment_urls jsonb DEFAULT '[]'::jsonb,
    send_push boolean DEFAULT true,
    publish_at timestamp with time zone DEFAULT now(),
    expires_at timestamp with time zone,
    is_published boolean DEFAULT false,
    created_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now()
);

CREATE TABLE public.announcement_reads (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    announcement_id uuid NOT NULL REFERENCES public.announcements(id) ON DELETE CASCADE,
    profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
    read_at timestamp with time zone DEFAULT now(),
    UNIQUE(announcement_id, profile_id)
);

CREATE TABLE public.tasks (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    branch_id uuid REFERENCES public.branches(id) ON DELETE SET NULL,
    department_id uuid REFERENCES public.departments(id) ON DELETE SET NULL,
    parent_task_id uuid REFERENCES public.tasks(id) ON DELETE CASCADE,
    title text NOT NULL,
    description text,
    assigned_to uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    assigned_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    priority text NOT NULL DEFAULT 'normal' CHECK (priority IN ('low', 'normal', 'high', 'urgent')),
    status text NOT NULL DEFAULT 'todo'
        CHECK (status IN ('todo', 'in_progress', 'review', 'done', 'cancelled')),
    start_date date,
    due_date date,
    completed_at timestamp with time zone,
    progress integer DEFAULT 0 CHECK (progress BETWEEN 0 AND 100),
    related_entity_type text,
    related_entity_id uuid,
    attachment_urls jsonb DEFAULT '[]'::jsonb,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now()
);

CREATE TABLE public.task_comments (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    task_id uuid NOT NULL REFERENCES public.tasks(id) ON DELETE CASCADE,
    author_id uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    comment text NOT NULL,
    attachment_urls jsonb DEFAULT '[]'::jsonb,
    created_at timestamp with time zone DEFAULT now()
);


-- ============================================================================
-- 🚚 2.9 التوصيل: العملاء والمستودعات والأسطول
-- ============================================================================
-- ربط التاجر بحساب دخول (بوابة التاجر)
ALTER TABLE public.merchants
    ADD COLUMN IF NOT EXISTS profile_id uuid REFERENCES public.profiles(id) ON DELETE SET NULL;

CREATE TABLE public.customers (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    merchant_id uuid REFERENCES public.merchants(id) ON DELETE SET NULL,
    name text NOT NULL,
    phone text NOT NULL,
    phone_2 text,
    email text,
    gender text CHECK (gender IN ('male', 'female', 'other')),
    preferred_language_id uuid REFERENCES public.languages(id) ON DELETE SET NULL,
    total_shipments integer DEFAULT 0 CHECK (total_shipments >= 0),
    delivered_shipments integer DEFAULT 0 CHECK (delivered_shipments >= 0),
    returned_shipments integer DEFAULT 0 CHECK (returned_shipments >= 0),
    is_blacklisted boolean DEFAULT false,
    blacklist_reason text,
    notes text,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    UNIQUE(company_id, phone)
);

CREATE TABLE public.customer_addresses (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    customer_id uuid NOT NULL REFERENCES public.customers(id) ON DELETE CASCADE,
    label text DEFAULT 'home',
    address text NOT NULL,
    building text,
    floor text,
    apartment text,
    landmark text,
    city text,
    state text,
    country_id uuid REFERENCES public.countries(id) ON DELETE SET NULL,
    delivery_zone_id uuid REFERENCES public.delivery_zones(id) ON DELETE SET NULL,
    latitude numeric(10, 6) CHECK (latitude BETWEEN -90 AND 90),
    longitude numeric(10, 6) CHECK (longitude BETWEEN -180 AND 180),
    is_default boolean DEFAULT false,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now()
);
CREATE UNIQUE INDEX uq_customer_addresses_default
    ON public.customer_addresses(customer_id) WHERE is_default;

CREATE TABLE public.warehouses (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    branch_id uuid REFERENCES public.branches(id) ON DELETE SET NULL,
    code text NOT NULL,
    name text NOT NULL,
    warehouse_type text NOT NULL DEFAULT 'hub'
        CHECK (warehouse_type IN ('hub', 'sorting_center', 'storage', 'pickup_point', 'returns')),
    address text,
    city text,
    latitude numeric(10, 6),
    longitude numeric(10, 6),
    capacity integer CHECK (capacity >= 0),
    manager_id uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    phone text,
    is_active boolean DEFAULT true,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    UNIQUE(company_id, code)
);

CREATE TABLE public.vehicles (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    branch_id uuid REFERENCES public.branches(id) ON DELETE SET NULL,
    plate_number text NOT NULL,
    vehicle_type text NOT NULL CHECK (vehicle_type IN ('car', 'van', 'truck', 'motorcycle', 'bicycle', 'other')),
    make text,
    model text,
    year integer CHECK (year BETWEEN 1980 AND 2100),
    color text,
    vin text,
    ownership text DEFAULT 'company' CHECK (ownership IN ('company', 'rented', 'representative')),
    max_weight_kg numeric CHECK (max_weight_kg >= 0),
    max_volume_m3 numeric CHECK (max_volume_m3 >= 0),
    fuel_type text CHECK (fuel_type IN ('petrol', 'diesel', 'electric', 'hybrid', 'none')),
    odometer_km numeric DEFAULT 0 CHECK (odometer_km >= 0),
    registration_expiry date,
    insurance_expiry date,
    inspection_expiry date,
    insurance_company text,
    insurance_policy_number text,
    gps_device_id uuid REFERENCES public.devices(id) ON DELETE SET NULL,
    status text NOT NULL DEFAULT 'available'
        CHECK (status IN ('available', 'in_use', 'maintenance', 'out_of_service', 'sold')),
    purchase_date date,
    purchase_price numeric CHECK (purchase_price >= 0),
    notes text,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    UNIQUE(company_id, plate_number)
);

CREATE TABLE public.vehicle_assignments (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    vehicle_id uuid NOT NULL REFERENCES public.vehicles(id) ON DELETE CASCADE,
    representative_id uuid NOT NULL REFERENCES public.representatives(id) ON DELETE CASCADE,
    assigned_at timestamp with time zone NOT NULL DEFAULT now(),
    returned_at timestamp with time zone,
    start_odometer_km numeric CHECK (start_odometer_km >= 0),
    end_odometer_km numeric CHECK (end_odometer_km >= 0),
    assigned_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    condition_notes text,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    CHECK (returned_at IS NULL OR returned_at >= assigned_at)
);
-- المركبة لا تُسلَّم لمندوبَين في نفس الوقت
CREATE UNIQUE INDEX uq_vehicle_assignments_open
    ON public.vehicle_assignments(vehicle_id) WHERE returned_at IS NULL;

CREATE TABLE public.vehicle_maintenance (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    vehicle_id uuid NOT NULL REFERENCES public.vehicles(id) ON DELETE CASCADE,
    maintenance_type text NOT NULL CHECK (maintenance_type IN (
        'periodic', 'repair', 'oil_change', 'tires', 'accident', 'inspection', 'other'
    )),
    description text,
    service_date date NOT NULL DEFAULT CURRENT_DATE,
    odometer_km numeric CHECK (odometer_km >= 0),
    cost numeric DEFAULT 0 CHECK (cost >= 0),
    currency_id uuid REFERENCES public.currencies(id) ON DELETE SET NULL,
    workshop text,
    next_service_date date,
    next_service_odometer_km numeric,
    invoice_url text,
    status text NOT NULL DEFAULT 'completed' CHECK (status IN ('scheduled', 'in_progress', 'completed', 'cancelled')),
    created_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now()
);

CREATE TABLE public.fuel_logs (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    vehicle_id uuid NOT NULL REFERENCES public.vehicles(id) ON DELETE CASCADE,
    representative_id uuid REFERENCES public.representatives(id) ON DELETE SET NULL,
    filled_at timestamp with time zone NOT NULL DEFAULT now(),
    liters numeric NOT NULL CHECK (liters > 0),
    cost numeric NOT NULL CHECK (cost >= 0),
    currency_id uuid REFERENCES public.currencies(id) ON DELETE SET NULL,
    odometer_km numeric CHECK (odometer_km >= 0),
    station text,
    receipt_url text,
    created_at timestamp with time zone DEFAULT now()
);

-- ============================================================================
-- 📦 2.10 الشحنات (الجدول الأساسي الذي كان ناقصاً)
-- ============================================================================
CREATE TABLE public.shipments (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    branch_id uuid REFERENCES public.branches(id) ON DELETE SET NULL,

    -- التعريف
    tracking_number text NOT NULL,
    barcode text,
    reference_number text,                       -- مرجع التاجر
    order_id uuid REFERENCES public.orders(id) ON DELETE SET NULL,
    shipment_type text NOT NULL DEFAULT 'delivery'
        CHECK (shipment_type IN ('delivery', 'pickup', 'return', 'exchange', 'transfer')),
    source text NOT NULL DEFAULT 'manual'
        CHECK (source IN ('manual', 'merchant_portal', 'api', 'import', 'mobile_app')),
    priority text NOT NULL DEFAULT 'normal' CHECK (priority IN ('low', 'normal', 'high', 'urgent')),

    -- الأطراف
    merchant_id uuid REFERENCES public.merchants(id) ON DELETE RESTRICT,
    customer_id uuid REFERENCES public.customers(id) ON DELETE SET NULL,
    representative_id uuid REFERENCES public.representatives(id) ON DELETE SET NULL,          -- مندوب التوصيل الحالي
    pickup_representative_id uuid REFERENCES public.representatives(id) ON DELETE SET NULL,   -- مندوب الاستلام
    service_type_id uuid REFERENCES public.service_types(id) ON DELETE SET NULL,

    -- المرسل
    sender_name text,
    sender_phone text,
    sender_address text,
    sender_city text,
    sender_latitude numeric(10, 6),
    sender_longitude numeric(10, 6),
    pickup_zone_id uuid REFERENCES public.delivery_zones(id) ON DELETE SET NULL,

    -- المستلم
    recipient_name text NOT NULL,
    recipient_phone text NOT NULL,
    recipient_phone_2 text,
    recipient_address text NOT NULL,
    recipient_city text,
    recipient_state text,
    recipient_country_id uuid REFERENCES public.countries(id) ON DELETE SET NULL,
    recipient_latitude numeric(10, 6) CHECK (recipient_latitude BETWEEN -90 AND 90),
    recipient_longitude numeric(10, 6) CHECK (recipient_longitude BETWEEN -180 AND 180),
    delivery_zone_id uuid REFERENCES public.delivery_zones(id) ON DELETE SET NULL,
    delivery_instructions text,

    -- الطرد
    content_description text,
    pieces_count integer NOT NULL DEFAULT 1 CHECK (pieces_count > 0),
    weight_kg numeric DEFAULT 0 CHECK (weight_kg >= 0),
    length_cm numeric CHECK (length_cm >= 0),
    width_cm numeric CHECK (width_cm >= 0),
    height_cm numeric CHECK (height_cm >= 0),
    volumetric_weight_kg numeric GENERATED ALWAYS AS (
        COALESCE(length_cm, 0) * COALESCE(width_cm, 0) * COALESCE(height_cm, 0) / 5000
    ) STORED,
    is_fragile boolean DEFAULT false,
    allow_open_package boolean DEFAULT false,
    requires_signature boolean DEFAULT false,
    requires_otp boolean DEFAULT false,

    -- المالية
    currency_id uuid REFERENCES public.currencies(id) ON DELETE SET NULL,
    declared_value numeric DEFAULT 0 CHECK (declared_value >= 0),
    cod_amount numeric NOT NULL DEFAULT 0 CHECK (cod_amount >= 0),        -- المبلغ المطلوب تحصيله
    delivery_fee numeric NOT NULL DEFAULT 0 CHECK (delivery_fee >= 0),
    extra_fees numeric NOT NULL DEFAULT 0 CHECK (extra_fees >= 0),
    discount_amount numeric NOT NULL DEFAULT 0 CHECK (discount_amount >= 0),
    tax_amount numeric NOT NULL DEFAULT 0 CHECK (tax_amount >= 0),
    total_fees numeric GENERATED ALWAYS AS (delivery_fee + extra_fees + tax_amount - discount_amount) STORED,
    fee_payer text NOT NULL DEFAULT 'merchant' CHECK (fee_payer IN ('merchant', 'recipient', 'sender')),
    payment_method text NOT NULL DEFAULT 'cash_on_delivery'
        CHECK (payment_method IN ('cash_on_delivery', 'prepaid', 'credit_card', 'bank_transfer', 'wallet')),
    payment_status text NOT NULL DEFAULT 'pending'
        CHECK (payment_status IN ('pending', 'collected', 'paid', 'refunded', 'cancelled')),
    cod_collected_amount numeric DEFAULT 0 CHECK (cod_collected_amount >= 0),
    cod_collected_at timestamp with time zone,
    representative_commission numeric DEFAULT 0 CHECK (representative_commission >= 0),
    pricing_rule_id uuid REFERENCES public.pricing_rules(id) ON DELETE SET NULL,
    merchant_settlement_id uuid REFERENCES public.settlements(id) ON DELETE SET NULL,
    representative_settlement_id uuid REFERENCES public.settlements(id) ON DELETE SET NULL,

    -- الحالة والمسار
    status text NOT NULL DEFAULT 'created' CHECK (status IN (
        'created', 'pending_pickup', 'picked_up', 'at_facility', 'in_transit',
        'out_for_delivery', 'delivered', 'partially_delivered', 'failed_delivery',
        'rescheduled', 'on_hold', 'returning', 'returned', 'cancelled', 'lost', 'damaged'
    )),
    status_id uuid REFERENCES public.shipment_statuses(id) ON DELETE SET NULL,  -- الحالة التفصيلية المخصصة للشركة
    current_branch_id uuid REFERENCES public.branches(id) ON DELETE SET NULL,
    destination_branch_id uuid REFERENCES public.branches(id) ON DELETE SET NULL,
    warehouse_id uuid REFERENCES public.warehouses(id) ON DELETE SET NULL,
    current_manifest_id uuid REFERENCES public.manifests(id) ON DELETE SET NULL,
    attempts_count integer NOT NULL DEFAULT 0 CHECK (attempts_count >= 0),
    max_attempts integer NOT NULL DEFAULT 3 CHECK (max_attempts > 0),
    failure_reason text,
    cancellation_reason text,

    -- المواعيد
    scheduled_pickup_at timestamp with time zone,
    scheduled_delivery_at timestamp with time zone,
    expected_delivery_date date,
    picked_up_at timestamp with time zone,
    out_for_delivery_at timestamp with time zone,
    delivered_at timestamp with time zone,
    returned_at timestamp with time zone,
    cancelled_at timestamp with time zone,

    -- متفرقات
    notes text,
    internal_notes text,
    metadata jsonb DEFAULT '{}'::jsonb,
    created_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    updated_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    deleted_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),

    UNIQUE(company_id, tracking_number)
);
CREATE INDEX idx_shipments_company_status ON public.shipments(company_id, status);
CREATE INDEX idx_shipments_company_created ON public.shipments(company_id, created_at DESC);
CREATE INDEX idx_shipments_recipient_phone ON public.shipments(recipient_phone);
CREATE INDEX idx_shipments_barcode ON public.shipments(barcode) WHERE barcode IS NOT NULL;
CREATE INDEX idx_shipments_reference ON public.shipments(company_id, reference_number) WHERE reference_number IS NOT NULL;
CREATE INDEX idx_shipments_rep_active ON public.shipments(representative_id, status)
    WHERE status IN ('picked_up', 'in_transit', 'out_for_delivery', 'rescheduled');
CREATE INDEX idx_shipments_unsettled_merchant ON public.shipments(merchant_id)
    WHERE merchant_settlement_id IS NULL AND status = 'delivered';
CREATE INDEX idx_shipments_expected_date ON public.shipments(expected_delivery_date);

CREATE TABLE public.shipment_items (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    shipment_id uuid NOT NULL REFERENCES public.shipments(id) ON DELETE CASCADE,
    sku text,
    name text NOT NULL,
    quantity integer NOT NULL DEFAULT 1 CHECK (quantity > 0),
    unit_price numeric DEFAULT 0 CHECK (unit_price >= 0),
    weight_kg numeric CHECK (weight_kg >= 0),
    delivered_quantity integer DEFAULT 0 CHECK (delivered_quantity >= 0),
    returned_quantity integer DEFAULT 0 CHECK (returned_quantity >= 0),
    notes text,
    created_at timestamp with time zone DEFAULT now(),
    CHECK (delivered_quantity + returned_quantity <= quantity)
);

-- محاولات التوصيل
CREATE TABLE public.delivery_attempts (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    shipment_id uuid NOT NULL REFERENCES public.shipments(id) ON DELETE CASCADE,
    representative_id uuid REFERENCES public.representatives(id) ON DELETE SET NULL,
    manifest_id uuid REFERENCES public.manifests(id) ON DELETE SET NULL,
    attempt_number integer NOT NULL CHECK (attempt_number > 0),
    attempted_at timestamp with time zone NOT NULL DEFAULT now(),
    result text NOT NULL CHECK (result IN ('delivered', 'partially_delivered', 'failed', 'rescheduled', 'refused')),
    failure_reason text CHECK (failure_reason IN (
        'no_answer', 'wrong_address', 'customer_not_available', 'customer_refused',
        'phone_off', 'reschedule_requested', 'payment_issue', 'damaged', 'other'
    )),
    rescheduled_to timestamp with time zone,
    latitude numeric(10, 6),
    longitude numeric(10, 6),
    call_attempts integer DEFAULT 0 CHECK (call_attempts >= 0),
    photo_urls jsonb DEFAULT '[]'::jsonb,
    notes text,
    created_at timestamp with time zone DEFAULT now(),
    UNIQUE(shipment_id, attempt_number)
);

-- إثبات التسليم
CREATE TABLE public.proof_of_delivery (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    shipment_id uuid NOT NULL UNIQUE REFERENCES public.shipments(id) ON DELETE CASCADE,
    delivery_attempt_id uuid REFERENCES public.delivery_attempts(id) ON DELETE SET NULL,
    representative_id uuid REFERENCES public.representatives(id) ON DELETE SET NULL,
    received_by_name text NOT NULL,
    receiver_relationship text,
    receiver_national_id text,
    signature_url text,
    photo_urls jsonb DEFAULT '[]'::jsonb,
    otp_verified boolean DEFAULT false,
    collected_amount numeric DEFAULT 0 CHECK (collected_amount >= 0),
    collection_method text CHECK (collection_method IN ('cash', 'card', 'wallet', 'bank_transfer', 'none')),
    latitude numeric(10, 6),
    longitude numeric(10, 6),
    delivered_at timestamp with time zone NOT NULL DEFAULT now(),
    notes text,
    created_at timestamp with time zone DEFAULT now()
);

-- طلبات الاستلام من التاجر
CREATE TABLE public.pickup_requests (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    branch_id uuid REFERENCES public.branches(id) ON DELETE SET NULL,
    merchant_id uuid NOT NULL REFERENCES public.merchants(id) ON DELETE CASCADE,
    request_number text NOT NULL,
    pickup_address text NOT NULL,
    pickup_latitude numeric(10, 6),
    pickup_longitude numeric(10, 6),
    contact_name text,
    contact_phone text,
    expected_shipments integer DEFAULT 1 CHECK (expected_shipments > 0),
    actual_shipments integer DEFAULT 0 CHECK (actual_shipments >= 0),
    requested_for timestamp with time zone NOT NULL,
    representative_id uuid REFERENCES public.representatives(id) ON DELETE SET NULL,
    manifest_id uuid REFERENCES public.manifests(id) ON DELETE SET NULL,
    status text NOT NULL DEFAULT 'pending'
        CHECK (status IN ('pending', 'assigned', 'in_progress', 'completed', 'failed', 'cancelled')),
    completed_at timestamp with time zone,
    notes text,
    created_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    UNIQUE(company_id, request_number)
);

-- تتبع مواقع المندوبين (GPS)
CREATE TABLE public.representative_locations (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    representative_id uuid NOT NULL REFERENCES public.representatives(id) ON DELETE CASCADE,
    latitude numeric(10, 6) NOT NULL CHECK (latitude BETWEEN -90 AND 90),
    longitude numeric(10, 6) NOT NULL CHECK (longitude BETWEEN -180 AND 180),
    accuracy_meters numeric,
    speed_kmh numeric,
    heading numeric,
    battery_level integer CHECK (battery_level BETWEEN 0 AND 100),
    is_mock_location boolean DEFAULT false,
    manifest_id uuid REFERENCES public.manifests(id) ON DELETE SET NULL,
    recorded_at timestamp with time zone NOT NULL DEFAULT now(),
    created_at timestamp with time zone DEFAULT now()
);
CREATE INDEX idx_rep_locations_rep_time ON public.representative_locations(representative_id, recorded_at DESC);
CREATE INDEX idx_rep_locations_recorded_brin ON public.representative_locations USING brin(recorded_at);

CREATE TABLE public.representative_ratings (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    representative_id uuid NOT NULL REFERENCES public.representatives(id) ON DELETE CASCADE,
    shipment_id uuid REFERENCES public.shipments(id) ON DELETE SET NULL,
    rated_by_type text NOT NULL CHECK (rated_by_type IN ('customer', 'merchant', 'supervisor')),
    rated_by_profile_id uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    rating integer NOT NULL CHECK (rating BETWEEN 1 AND 5),
    comment text,
    created_at timestamp with time zone DEFAULT now()
);
CREATE UNIQUE INDEX uq_rep_ratings_shipment
    ON public.representative_ratings(shipment_id, rated_by_type) WHERE shipment_id IS NOT NULL;

-- ============================================================================
-- 💵 2.11 المالية: التحصيل، المحافظ، الفواتير، المدفوعات
-- ============================================================================
-- توريد النقد المحصّل من المندوب إلى الخزينة
CREATE TABLE public.cash_handovers (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    branch_id uuid REFERENCES public.branches(id) ON DELETE SET NULL,
    handover_number text NOT NULL,
    representative_id uuid NOT NULL REFERENCES public.representatives(id) ON DELETE RESTRICT,
    expected_amount numeric NOT NULL DEFAULT 0 CHECK (expected_amount >= 0),
    received_amount numeric NOT NULL DEFAULT 0 CHECK (received_amount >= 0),
    difference numeric GENERATED ALWAYS AS (received_amount - expected_amount) STORED,
    currency_id uuid REFERENCES public.currencies(id) ON DELETE SET NULL,
    method text NOT NULL DEFAULT 'cash' CHECK (method IN ('cash', 'bank_deposit', 'bank_transfer', 'wallet')),
    reference_number text,
    receipt_url text,
    received_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    handed_over_at timestamp with time zone NOT NULL DEFAULT now(),
    status text NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'confirmed', 'disputed', 'cancelled')),
    notes text,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    UNIQUE(company_id, handover_number)
);

-- مبالغ الدفع عند الاستلام لكل شحنة
CREATE TABLE public.cod_collections (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    shipment_id uuid NOT NULL REFERENCES public.shipments(id) ON DELETE CASCADE,
    representative_id uuid REFERENCES public.representatives(id) ON DELETE SET NULL,
    amount numeric NOT NULL CHECK (amount > 0),
    currency_id uuid REFERENCES public.currencies(id) ON DELETE SET NULL,
    collection_method text NOT NULL DEFAULT 'cash'
        CHECK (collection_method IN ('cash', 'card', 'wallet', 'bank_transfer')),
    reference_number text,
    collected_at timestamp with time zone NOT NULL DEFAULT now(),
    cash_handover_id uuid REFERENCES public.cash_handovers(id) ON DELETE SET NULL,
    status text NOT NULL DEFAULT 'with_representative'
        CHECK (status IN ('with_representative', 'handed_over', 'settled_to_merchant', 'cancelled')),
    notes text,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now()
);
CREATE INDEX idx_cod_collections_pending ON public.cod_collections(representative_id)
    WHERE status = 'with_representative';

CREATE TABLE public.merchant_wallets (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    merchant_id uuid NOT NULL REFERENCES public.merchants(id) ON DELETE CASCADE,
    currency_id uuid NOT NULL REFERENCES public.currencies(id) ON DELETE RESTRICT,
    balance numeric NOT NULL DEFAULT 0,
    pending_balance numeric NOT NULL DEFAULT 0 CHECK (pending_balance >= 0),
    is_frozen boolean DEFAULT false,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    UNIQUE(merchant_id, currency_id)
);

CREATE TABLE public.wallet_transactions (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    wallet_id uuid NOT NULL REFERENCES public.merchant_wallets(id) ON DELETE CASCADE,
    transaction_type text NOT NULL CHECK (transaction_type IN (
        'cod_credit', 'delivery_fee', 'return_fee', 'settlement_payout',
        'top_up', 'refund', 'adjustment', 'penalty'
    )),
    direction text NOT NULL CHECK (direction IN ('credit', 'debit')),
    amount numeric NOT NULL CHECK (amount > 0),
    balance_after numeric,
    shipment_id uuid REFERENCES public.shipments(id) ON DELETE SET NULL,
    settlement_id uuid REFERENCES public.settlements(id) ON DELETE SET NULL,
    description text,
    created_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    created_at timestamp with time zone DEFAULT now()
);

CREATE TABLE public.invoices (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    branch_id uuid REFERENCES public.branches(id) ON DELETE SET NULL,
    merchant_id uuid NOT NULL REFERENCES public.merchants(id) ON DELETE RESTRICT,
    settlement_id uuid REFERENCES public.settlements(id) ON DELETE SET NULL,
    invoice_number text NOT NULL,
    invoice_date date NOT NULL DEFAULT CURRENT_DATE,
    due_date date,
    period_start date,
    period_end date,
    subtotal numeric NOT NULL DEFAULT 0 CHECK (subtotal >= 0),
    discount_amount numeric NOT NULL DEFAULT 0 CHECK (discount_amount >= 0),
    tax_rate numeric NOT NULL DEFAULT 0 CHECK (tax_rate >= 0 AND tax_rate <= 100),
    tax_amount numeric NOT NULL DEFAULT 0 CHECK (tax_amount >= 0),
    total_amount numeric GENERATED ALWAYS AS (subtotal - discount_amount + tax_amount) STORED,
    paid_amount numeric NOT NULL DEFAULT 0 CHECK (paid_amount >= 0),
    currency_id uuid REFERENCES public.currencies(id) ON DELETE SET NULL,
    status text NOT NULL DEFAULT 'draft'
        CHECK (status IN ('draft', 'issued', 'partially_paid', 'paid', 'overdue', 'cancelled')),
    pdf_url text,
    notes text,
    created_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    UNIQUE(company_id, invoice_number),
    CHECK (due_date IS NULL OR due_date >= invoice_date)
);

CREATE TABLE public.invoice_items (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    invoice_id uuid NOT NULL REFERENCES public.invoices(id) ON DELETE CASCADE,
    shipment_id uuid REFERENCES public.shipments(id) ON DELETE SET NULL,
    description text NOT NULL,
    quantity numeric NOT NULL DEFAULT 1 CHECK (quantity > 0),
    unit_price numeric NOT NULL DEFAULT 0 CHECK (unit_price >= 0),
    line_total numeric GENERATED ALWAYS AS (quantity * unit_price) STORED,
    created_at timestamp with time zone DEFAULT now()
);

CREATE TABLE public.payments (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    branch_id uuid REFERENCES public.branches(id) ON DELETE SET NULL,
    payment_number text NOT NULL,
    direction text NOT NULL CHECK (direction IN ('incoming', 'outgoing')),
    party_type text NOT NULL CHECK (party_type IN ('merchant', 'representative', 'employee', 'supplier', 'other')),
    merchant_id uuid REFERENCES public.merchants(id) ON DELETE SET NULL,
    representative_id uuid REFERENCES public.representatives(id) ON DELETE SET NULL,
    invoice_id uuid REFERENCES public.invoices(id) ON DELETE SET NULL,
    settlement_id uuid REFERENCES public.settlements(id) ON DELETE SET NULL,
    amount numeric NOT NULL CHECK (amount > 0),
    currency_id uuid REFERENCES public.currencies(id) ON DELETE SET NULL,
    payment_method text NOT NULL CHECK (payment_method IN (
        'cash', 'bank_transfer', 'check', 'credit_card', 'mobile_wallet', 'online_payment'
    )),
    reference_number text,
    payment_date date NOT NULL DEFAULT CURRENT_DATE,
    receipt_url text,
    status text NOT NULL DEFAULT 'completed'
        CHECK (status IN ('pending', 'completed', 'failed', 'refunded', 'cancelled')),
    notes text,
    created_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    UNIQUE(company_id, payment_number)
);

-- ============================================================================
-- 🎧 2.12 الدعم والشكاوى
-- ============================================================================
CREATE TABLE public.support_tickets (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    branch_id uuid REFERENCES public.branches(id) ON DELETE SET NULL,
    ticket_number text NOT NULL,
    subject text NOT NULL,
    description text,
    category text NOT NULL DEFAULT 'general' CHECK (category IN (
        'general', 'delayed_shipment', 'lost_shipment', 'damaged_shipment',
        'cod_issue', 'representative_complaint', 'settlement', 'technical', 'hr'
    )),
    priority text NOT NULL DEFAULT 'normal' CHECK (priority IN ('low', 'normal', 'high', 'urgent')),
    status text NOT NULL DEFAULT 'open'
        CHECK (status IN ('open', 'in_progress', 'waiting_customer', 'resolved', 'closed')),
    opened_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    merchant_id uuid REFERENCES public.merchants(id) ON DELETE SET NULL,
    customer_id uuid REFERENCES public.customers(id) ON DELETE SET NULL,
    shipment_id uuid REFERENCES public.shipments(id) ON DELETE SET NULL,
    assigned_to uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    first_response_at timestamp with time zone,
    resolved_at timestamp with time zone,
    closed_at timestamp with time zone,
    satisfaction_rating integer CHECK (satisfaction_rating BETWEEN 1 AND 5),
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    UNIQUE(company_id, ticket_number)
);

CREATE TABLE public.ticket_messages (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    ticket_id uuid NOT NULL REFERENCES public.support_tickets(id) ON DELETE CASCADE,
    sender_id uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    message text NOT NULL,
    is_internal boolean DEFAULT false,
    attachment_urls jsonb DEFAULT '[]'::jsonb,
    created_at timestamp with time zone DEFAULT now()
);

-- ============================================================================
-- 🔔 2.13 الإشعارات لجميع الأجهزة
-- ============================================================================
-- أجهزة المستخدمين المسجّلة لاستقبال الإشعارات (أندرويد / آيفون / ويب / هواوي / سطح المكتب)
CREATE TABLE public.user_devices (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
    device_id uuid REFERENCES public.devices(id) ON DELETE SET NULL,   -- إن كان جهازاً مملوكاً للشركة
    platform text NOT NULL CHECK (platform IN ('android', 'ios', 'web', 'huawei', 'windows', 'macos')),
    push_provider text NOT NULL CHECK (push_provider IN ('fcm', 'apns', 'webpush', 'hms', 'onesignal', 'expo')),
    push_token text NOT NULL,
    webpush_p256dh text,
    webpush_auth text,
    device_uid text,
    device_name text,
    device_model text,
    os_version text,
    app_version text,
    locale text DEFAULT 'ar',
    timezone text,
    notifications_enabled boolean NOT NULL DEFAULT true,
    is_active boolean NOT NULL DEFAULT true,
    last_seen_at timestamp with time zone DEFAULT now(),
    token_invalidated_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    UNIQUE(push_provider, push_token),
    CHECK (push_provider <> 'webpush' OR (webpush_p256dh IS NOT NULL AND webpush_auth IS NOT NULL))
);
CREATE INDEX idx_user_devices_active ON public.user_devices(profile_id) WHERE is_active AND notifications_enabled;

ALTER TABLE public.user_sessions
    ADD CONSTRAINT fk_user_sessions_user_device
    FOREIGN KEY (user_device_id) REFERENCES public.user_devices(id) ON DELETE SET NULL;

CREATE TABLE public.notification_templates (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    event_key text NOT NULL,          -- shipment.delivered, leave.approved ...
    category text NOT NULL DEFAULT 'general',
    channel text NOT NULL CHECK (channel IN ('in_app', 'push', 'email', 'sms', 'whatsapp')),
    language_code character(2) NOT NULL DEFAULT 'ar',
    title text NOT NULL,              -- يدعم المتغيرات مثل {{tracking_number}}
    body text NOT NULL,
    variables jsonb DEFAULT '[]'::jsonb,
    is_active boolean DEFAULT true,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    UNIQUE(company_id, event_key, channel, language_code)
);

-- تفضيلات كل مستخدم لكل فئة إشعارات
CREATE TABLE public.notification_preferences (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
    category text NOT NULL DEFAULT 'all',
    in_app_enabled boolean NOT NULL DEFAULT true,
    push_enabled boolean NOT NULL DEFAULT true,
    email_enabled boolean NOT NULL DEFAULT false,
    sms_enabled boolean NOT NULL DEFAULT false,
    whatsapp_enabled boolean NOT NULL DEFAULT false,
    quiet_hours_start time,
    quiet_hours_end time,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    UNIQUE(profile_id, category)
);

CREATE TABLE public.notifications (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    recipient_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
    sender_id uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
    event_key text NOT NULL,
    category text NOT NULL DEFAULT 'general' CHECK (category IN (
        'general', 'shipments', 'attendance', 'leaves', 'payroll', 'requests',
        'approvals', 'finance', 'tasks', 'announcements', 'support', 'security', 'system'
    )),
    priority text NOT NULL DEFAULT 'normal' CHECK (priority IN ('low', 'normal', 'high', 'urgent')),
    title text NOT NULL,
    body text NOT NULL,
    data jsonb DEFAULT '{}'::jsonb,
    entity_type text,
    entity_id uuid,
    action_url text,
    image_url text,
    is_read boolean NOT NULL DEFAULT false,
    read_at timestamp with time zone,
    scheduled_at timestamp with time zone,
    expires_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now()
);
CREATE INDEX idx_notifications_recipient ON public.notifications(recipient_id, created_at DESC);
CREATE INDEX idx_notifications_unread ON public.notifications(recipient_id) WHERE NOT is_read;
CREATE INDEX idx_notifications_entity ON public.notifications(entity_type, entity_id);

-- طابور الإرسال: صف لكل قناة ولكل جهاز
CREATE TABLE public.notification_deliveries (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
    notification_id uuid NOT NULL REFERENCES public.notifications(id) ON DELETE CASCADE,
    channel text NOT NULL CHECK (channel IN ('push', 'email', 'sms', 'whatsapp')),
    user_device_id uuid REFERENCES public.user_devices(id) ON DELETE CASCADE,
    destination text,                 -- بريد أو رقم جوال لقنوات غير الدفع
    provider text,
    status text NOT NULL DEFAULT 'pending' CHECK (status IN (
        'pending', 'processing', 'sent', 'delivered', 'opened', 'failed', 'skipped'
    )),
    attempts integer NOT NULL DEFAULT 0 CHECK (attempts >= 0),
    max_attempts integer NOT NULL DEFAULT 5,
    next_attempt_at timestamp with time zone NOT NULL DEFAULT now(),
    provider_message_id text,
    error_code text,
    error_message text,
    sent_at timestamp with time zone,
    delivered_at timestamp with time zone,
    opened_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now(),
    updated_at timestamp with time zone DEFAULT now(),
    CHECK (channel <> 'push' OR user_device_id IS NOT NULL)
);
CREATE INDEX idx_notification_deliveries_queue ON public.notification_deliveries(next_attempt_at)
    WHERE status = 'pending';


-- ████████████████████████████████████████████████████████████████████████████
-- القسم الثالث: العلاقات المؤجلة، الدوال، المشغّلات، البيانات الأساسية، الحماية
-- ████████████████████████████████████████████████████████████████████████████

-- ============================================================================
-- 🔗 3.1 العلاقات التي كانت معلّقة في الملف الأصلي
-- ============================================================================
ALTER TABLE public.advance_installments
    ADD CONSTRAINT fk_advance_installments_payment_id
    FOREIGN KEY (payment_id) REFERENCES public.salary_payments(id) ON DELETE SET NULL;

ALTER TABLE public.rewards
    ADD CONSTRAINT fk_rewards_payment_id
    FOREIGN KEY (payment_id) REFERENCES public.salary_payments(id) ON DELETE SET NULL;

ALTER TABLE public.deductions
    ADD CONSTRAINT fk_deductions_payment_id
    FOREIGN KEY (payment_id) REFERENCES public.salary_payments(id) ON DELETE SET NULL;

ALTER TABLE public.absences
    ADD CONSTRAINT fk_absences_payment_id
    FOREIGN KEY (payment_id) REFERENCES public.salary_payments(id) ON DELETE SET NULL;

ALTER TABLE public.manifest_items
    ADD CONSTRAINT fk_manifest_items_shipment_id
    FOREIGN KEY (shipment_id) REFERENCES public.shipments(id) ON DELETE CASCADE;

ALTER TABLE public.shipment_tracking
    ADD CONSTRAINT fk_shipment_tracking_shipment_id
    FOREIGN KEY (shipment_id) REFERENCES public.shipments(id) ON DELETE CASCADE;

ALTER TABLE public.settlement_items
    ADD CONSTRAINT fk_settlement_items_shipment_id
    FOREIGN KEY (shipment_id) REFERENCES public.shipments(id) ON DELETE CASCADE;

ALTER TABLE public.returns
    ADD CONSTRAINT fk_returns_shipment_id
    FOREIGN KEY (shipment_id) REFERENCES public.shipments(id) ON DELETE CASCADE;

ALTER TABLE public.orders
    ADD CONSTRAINT fk_orders_shipment_id
    FOREIGN KEY (shipment_id) REFERENCES public.shipments(id) ON DELETE SET NULL;

ALTER TABLE public.shipment_history
    ADD CONSTRAINT fk_shipment_history_shipment_id
    FOREIGN KEY (shipment_id) REFERENCES public.shipments(id) ON DELETE CASCADE;

-- ربط المندوب بجهازه
ALTER TABLE public.representatives
    ADD CONSTRAINT fk_representatives_device
    FOREIGN KEY (device_id) REFERENCES public.devices(id) ON DELETE SET NULL;

-- ربط الموظف بالمسمى الوظيفي
ALTER TABLE public.employees
    ADD COLUMN IF NOT EXISTS job_title_id uuid REFERENCES public.job_titles(id) ON DELETE SET NULL;

-- حالات التتبع يجب أن تغطي كل حالات الشحنة
ALTER TABLE public.shipment_tracking DROP CONSTRAINT IF EXISTS shipment_tracking_status_check;
ALTER TABLE public.shipment_tracking ADD CONSTRAINT shipment_tracking_status_check CHECK (status IN (
    'created', 'pending_pickup', 'picked_up', 'at_facility', 'in_transit',
    'out_for_delivery', 'delivered', 'partially_delivered', 'failed_delivery',
    'rescheduled', 'on_hold', 'returning', 'returned', 'cancelled', 'lost', 'damaged'
));

-- ============================================================================
-- 🔧 3.2 دوال الهوية والصلاحيات
-- ============================================================================
-- المستخدم الحالي: يضبطه الخادم لكل طلب عبر
--   SELECT set_config('app.current_user_id', '<profile uuid>', true);
-- ويُقرأ تلقائياً من رمز JWT (الحقل sub) إن وُجد.
CREATE OR REPLACE FUNCTION public.current_app_user_id()
RETURNS uuid
LANGUAGE plpgsql STABLE
SET search_path = public
AS $$
DECLARE
    v text;
BEGIN
    v := NULLIF(current_setting('app.current_user_id', true), '');
    IF v IS NULL THEN
        v := NULLIF(current_setting('request.jwt.claims', true), '')::jsonb ->> 'sub';
    END IF;
    RETURN v::uuid;
EXCEPTION WHEN others THEN
    RETURN NULL;
END;
$$;

CREATE OR REPLACE FUNCTION public.current_company_id()
RETURNS uuid
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public
AS $$
    SELECT company_id FROM public.profiles
    WHERE id = public.current_app_user_id() AND is_active;
$$;

-- هل يملك المستخدم صلاحية معينة؟ (المنع الفردي يغلب، ثم المنح الفردي، ثم الأدوار)
CREATE OR REPLACE FUNCTION public.has_permission(p_profile_id uuid, p_resource text, p_action text)
RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public
AS $$
    SELECT CASE
        WHEN NOT EXISTS (SELECT 1 FROM public.profiles WHERE id = p_profile_id AND is_active) THEN false
        WHEN EXISTS (
            SELECT 1 FROM public.user_permissions up
            JOIN public.permissions p ON p.id = up.permission_id
            WHERE up.profile_id = p_profile_id AND up.effect = 'deny'
              AND (up.expires_at IS NULL OR up.expires_at > now())
              AND p.resource = p_resource AND p.action = p_action
        ) THEN false
        WHEN EXISTS (
            SELECT 1 FROM public.user_permissions up
            JOIN public.permissions p ON p.id = up.permission_id
            WHERE up.profile_id = p_profile_id AND up.effect = 'grant'
              AND (up.expires_at IS NULL OR up.expires_at > now())
              AND p.is_active AND p.resource = p_resource AND p.action = p_action
        ) THEN true
        ELSE EXISTS (
            SELECT 1 FROM public.user_roles ur
            JOIN public.roles r ON r.id = ur.role_id AND r.is_active
            JOIN public.role_permissions rp ON rp.role_id = r.id
            JOIN public.permissions p ON p.id = rp.permission_id AND p.is_active
            WHERE ur.profile_id = p_profile_id
              AND ur.starts_at <= now()
              AND (ur.expires_at IS NULL OR ur.expires_at > now())
              AND p.resource = p_resource AND p.action = p_action
        )
    END;
$$;

-- نسخة مختصرة للمستخدم الحالي
CREATE OR REPLACE FUNCTION public.has_permission(p_resource text, p_action text)
RETURNS boolean
LANGUAGE sql STABLE
SET search_path = public
AS $$
    SELECT public.has_permission(public.current_app_user_id(), p_resource, p_action);
$$;

-- كل صلاحيات المستخدم الفعلية مع نطاق البيانات (تُحمَّل عند تسجيل الدخول)
CREATE OR REPLACE FUNCTION public.get_user_permissions(p_profile_id uuid)
RETURNS TABLE (resource text, action text, module text, data_scope text)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public
AS $$
    WITH role_perms AS (
        SELECT p.id, rp.data_scope
        FROM public.user_roles ur
        JOIN public.roles r ON r.id = ur.role_id AND r.is_active
        JOIN public.role_permissions rp ON rp.role_id = r.id
        JOIN public.permissions p ON p.id = rp.permission_id AND p.is_active
        WHERE ur.profile_id = p_profile_id
          AND ur.starts_at <= now()
          AND (ur.expires_at IS NULL OR ur.expires_at > now())
    ),
    overrides AS (
        SELECT permission_id, effect, data_scope
        FROM public.user_permissions
        WHERE profile_id = p_profile_id AND (expires_at IS NULL OR expires_at > now())
    ),
    merged AS (
        SELECT id, data_scope FROM role_perms
        UNION ALL
        SELECT permission_id, data_scope FROM overrides WHERE effect = 'grant'
    )
    SELECT p.resource, p.action, p.module,
           -- أوسع نطاق يفوز
           (ARRAY['all', 'branch', 'department', 'team', 'own'])[
               MIN(array_position(ARRAY['all', 'branch', 'department', 'team', 'own'], m.data_scope))
           ]
    FROM merged m
    JOIN public.permissions p ON p.id = m.id AND p.is_active
    WHERE NOT EXISTS (SELECT 1 FROM overrides o WHERE o.permission_id = m.id AND o.effect = 'deny')
      AND EXISTS (SELECT 1 FROM public.profiles pr WHERE pr.id = p_profile_id AND pr.is_active)
    GROUP BY p.resource, p.action, p.module;
$$;

-- ============================================================================
-- 🔢 3.3 توليد الأرقام المتسلسلة
-- ============================================================================
CREATE OR REPLACE FUNCTION public.next_sequence_number(p_company_id uuid, p_key text, p_default_prefix text DEFAULT '')
RETURNS text
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_year integer := EXTRACT(year FROM CURRENT_DATE)::integer;
    v_prefix text;
    v_padding integer;
    v_value bigint;
    v_include_year boolean;
BEGIN
    INSERT INTO public.number_sequences AS s (company_id, sequence_key, prefix, current_value, last_reset_year)
    VALUES (p_company_id, p_key, COALESCE(p_default_prefix, ''), 1, v_year)
    ON CONFLICT (company_id, sequence_key) DO UPDATE
        SET current_value = CASE
                WHEN s.include_year AND s.last_reset_year IS DISTINCT FROM v_year THEN 1
                ELSE s.current_value + 1 END,
            last_reset_year = v_year,
            updated_at = now()
    RETURNING s.prefix, s.padding, s.current_value, s.include_year
    INTO v_prefix, v_padding, v_value, v_include_year;

    RETURN COALESCE(v_prefix, '')
        || CASE WHEN v_include_year THEN to_char(v_year % 100, 'FM00') ELSE '' END
        || lpad(v_value::text, v_padding, '0');
END;
$$;

-- ============================================================================
-- 🔔 3.4 محرك الإشعارات
-- ============================================================================
-- تعويض المتغيرات {{name}} في القوالب
CREATE OR REPLACE FUNCTION public.render_template(p_template text, p_data jsonb)
RETURNS text
LANGUAGE plpgsql IMMUTABLE
AS $$
DECLARE
    v_result text := p_template;
    v_key text;
    v_value text;
BEGIN
    IF p_template IS NULL OR p_data IS NULL OR jsonb_typeof(p_data) <> 'object' THEN
        RETURN p_template;
    END IF;
    FOR v_key, v_value IN SELECT key, value FROM jsonb_each_text(p_data) LOOP
        v_result := replace(v_result, '{{' || v_key || '}}', COALESCE(v_value, ''));
    END LOOP;
    RETURN v_result;
END;
$$;

-- إنشاء إشعار وتوزيعه على كل أجهزة المستخدم وقنواته المفعّلة
CREATE OR REPLACE FUNCTION public.create_notification(
    p_company_id uuid,
    p_recipient_id uuid,
    p_event_key text,
    p_category text,
    p_title text,
    p_body text,
    p_data jsonb DEFAULT '{}'::jsonb,
    p_entity_type text DEFAULT NULL,
    p_entity_id uuid DEFAULT NULL,
    p_priority text DEFAULT 'normal',
    p_sender_id uuid DEFAULT NULL
)
RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_profile record;
    v_lang text;
    v_tpl record;
    v_title text := p_title;
    v_body text := p_body;
    v_push boolean := true;
    v_email boolean := false;
    v_sms boolean := false;
    v_whatsapp boolean := false;
    v_pref record;
    v_id uuid;
BEGIN
    SELECT pr.id, pr.email, pr.phone, pr.language_id INTO v_profile
    FROM public.profiles pr
    WHERE pr.id = p_recipient_id AND pr.company_id = p_company_id AND pr.is_active;
    IF NOT FOUND THEN
        RETURN NULL;
    END IF;

    SELECT COALESCE((SELECT l.code::text FROM public.languages l WHERE l.id = v_profile.language_id), 'ar') INTO v_lang;

    -- قالب الشركة إن وُجد (بلغة المستخدم ثم العربية)
    SELECT t.title, t.body INTO v_tpl
    FROM public.notification_templates t
    WHERE t.company_id = p_company_id AND t.event_key = p_event_key
      AND t.channel = 'in_app' AND t.is_active AND t.language_code IN (v_lang, 'ar')
    ORDER BY (t.language_code = v_lang) DESC
    LIMIT 1;
    IF FOUND THEN
        v_title := public.render_template(v_tpl.title, p_data);
        v_body := public.render_template(v_tpl.body, p_data);
    END IF;

    -- تفضيلات المستخدم (الفئة المحددة ثم العامة)
    SELECT np.push_enabled, np.email_enabled, np.sms_enabled, np.whatsapp_enabled INTO v_pref
    FROM public.notification_preferences np
    WHERE np.profile_id = p_recipient_id AND np.category IN (p_category, 'all')
    ORDER BY (np.category = p_category) DESC
    LIMIT 1;
    IF FOUND THEN
        v_push := v_pref.push_enabled;
        v_email := v_pref.email_enabled;
        v_sms := v_pref.sms_enabled;
        v_whatsapp := v_pref.whatsapp_enabled;
    END IF;

    INSERT INTO public.notifications (
        company_id, recipient_id, sender_id, event_key, category, priority,
        title, body, data, entity_type, entity_id
    ) VALUES (
        p_company_id, p_recipient_id, p_sender_id, p_event_key, p_category, p_priority,
        v_title, v_body, COALESCE(p_data, '{}'::jsonb), p_entity_type, p_entity_id
    ) RETURNING id INTO v_id;

    -- إشعار دفع لكل جهاز مسجّل (أندرويد، آيفون، ويب، هواوي ...)
    IF v_push OR p_priority = 'urgent' THEN
        INSERT INTO public.notification_deliveries (company_id, notification_id, channel, user_device_id, provider)
        SELECT p_company_id, v_id, 'push', d.id, d.push_provider
        FROM public.user_devices d
        WHERE d.profile_id = p_recipient_id AND d.is_active AND d.notifications_enabled;
    END IF;
    IF v_email AND v_profile.email IS NOT NULL THEN
        INSERT INTO public.notification_deliveries (company_id, notification_id, channel, destination)
        VALUES (p_company_id, v_id, 'email', v_profile.email);
    END IF;
    IF v_sms AND v_profile.phone IS NOT NULL THEN
        INSERT INTO public.notification_deliveries (company_id, notification_id, channel, destination)
        VALUES (p_company_id, v_id, 'sms', v_profile.phone);
    END IF;
    IF v_whatsapp AND v_profile.phone IS NOT NULL THEN
        INSERT INTO public.notification_deliveries (company_id, notification_id, channel, destination)
        VALUES (p_company_id, v_id, 'whatsapp', v_profile.phone);
    END IF;

    -- تنبيه لحظي للخوادم المستمعة (LISTEN notifications)
    PERFORM pg_notify('notifications', json_build_object(
        'id', v_id, 'company_id', p_company_id, 'recipient_id', p_recipient_id, 'event_key', p_event_key
    )::text);

    RETURN v_id;
END;
$$;

-- خدمة الإرسال تسحب دفعة من الطابور بأمان حتى مع عدة خوادم
CREATE OR REPLACE FUNCTION public.claim_notification_deliveries(p_limit integer DEFAULT 100)
RETURNS SETOF public.notification_deliveries
LANGUAGE sql SECURITY DEFINER
SET search_path = public
AS $$
    UPDATE public.notification_deliveries d
    SET status = 'processing', attempts = d.attempts + 1, updated_at = now()
    WHERE d.id IN (
        SELECT q.id FROM public.notification_deliveries q
        WHERE q.status = 'pending' AND q.next_attempt_at <= now()
        ORDER BY q.next_attempt_at
        FOR UPDATE SKIP LOCKED
        LIMIT GREATEST(p_limit, 1)
    )
    RETURNING d.*;
$$;

-- تسجيل نتيجة الإرسال (مع إعادة المحاولة التصاعدية وتعطيل الرموز المنتهية)
CREATE OR REPLACE FUNCTION public.complete_notification_delivery(
    p_delivery_id uuid,
    p_success boolean,
    p_provider_message_id text DEFAULT NULL,
    p_error_code text DEFAULT NULL,
    p_error_message text DEFAULT NULL,
    p_invalid_token boolean DEFAULT false
)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_device uuid;
BEGIN
    IF p_success THEN
        UPDATE public.notification_deliveries
        SET status = 'sent', sent_at = now(), provider_message_id = p_provider_message_id,
            error_code = NULL, error_message = NULL, updated_at = now()
        WHERE id = p_delivery_id;
        RETURN;
    END IF;

    UPDATE public.notification_deliveries
    SET status = CASE WHEN p_invalid_token OR attempts >= max_attempts THEN 'failed' ELSE 'pending' END,
        next_attempt_at = now() + (power(2, LEAST(attempts, 10)) * interval '1 minute'),
        error_code = p_error_code, error_message = p_error_message, updated_at = now()
    WHERE id = p_delivery_id
    RETURNING user_device_id INTO v_device;

    IF p_invalid_token AND v_device IS NOT NULL THEN
        UPDATE public.user_devices
        SET is_active = false, token_invalidated_at = now()
        WHERE id = v_device;
    END IF;
END;
$$;

CREATE OR REPLACE FUNCTION public.mark_notifications_read(p_notification_ids uuid[] DEFAULT NULL)
RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_count integer;
BEGIN
    UPDATE public.notifications
    SET is_read = true, read_at = now()
    WHERE recipient_id = public.current_app_user_id() AND NOT is_read
      AND (p_notification_ids IS NULL OR id = ANY(p_notification_ids));
    GET DIAGNOSTICS v_count = ROW_COUNT;
    RETURN v_count;
END;
$$;

-- ============================================================================
-- ⚙️ 3.5 المشغّلات (Triggers) للتكامل بين الأجزاء
-- ============================================================================
-- سجل التدقيق العام
CREATE OR REPLACE FUNCTION public.audit_row_change()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_old jsonb;
    v_new jsonb;
    v_row jsonb;
    v_company uuid;
    v_actor uuid;
    v_changed text[];
BEGIN
    -- التجهيز الآلي للشركة الجديدة لا يُسجَّل (آلاف الصفوف بلا فائدة)
    IF current_setting('app.skip_audit', true) = 'on' THEN
        RETURN NULL;
    END IF;
    IF TG_OP <> 'INSERT' THEN v_old := to_jsonb(OLD) - 'password_hash' - 'two_factor_secret'; END IF;
    IF TG_OP <> 'DELETE' THEN v_new := to_jsonb(NEW) - 'password_hash' - 'two_factor_secret'; END IF;
    v_row := COALESCE(v_new, v_old);

    IF TG_OP = 'UPDATE' THEN
        SELECT array_agg(n.key) INTO v_changed
        FROM jsonb_each(v_new) n
        WHERE n.key <> 'updated_at' AND n.value IS DISTINCT FROM v_old -> n.key;
        IF v_changed IS NULL THEN
            RETURN NULL;  -- لا تغيير فعلي
        END IF;
    END IF;

    SELECT c.id INTO v_company FROM public.companies c
    WHERE c.id = CASE WHEN TG_TABLE_NAME = 'companies' THEN (v_row ->> 'id')::uuid ELSE (v_row ->> 'company_id')::uuid END;
    SELECT p.id INTO v_actor FROM public.profiles p WHERE p.id = public.current_app_user_id();

    INSERT INTO public.audit_logs (company_id, profile_id, action, table_name, record_id, old_values, new_values, changed_fields)
    VALUES (v_company, v_actor, lower(TG_OP), TG_TABLE_NAME, (v_row ->> 'id')::uuid, v_old, v_new, v_changed);
    RETURN NULL;
END;
$$;

-- الأدوار الأساسية لا تُحذف
CREATE OR REPLACE FUNCTION public.protect_system_roles()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
    IF OLD.is_system AND EXISTS (SELECT 1 FROM public.companies WHERE id = OLD.company_id) THEN
        RAISE EXCEPTION 'لا يمكن حذف دور أساسي في النظام (%)', OLD.code USING ERRCODE = 'P0001';
    END IF;
    RETURN OLD;
END;
$$;
CREATE TRIGGER trg_roles_protect_system
    BEFORE DELETE ON public.roles
    FOR EACH ROW EXECUTE FUNCTION public.protect_system_roles();

-- إسناد الدور الافتراضي لكل مستخدم جديد حسب نوعه
CREATE OR REPLACE FUNCTION public.assign_default_role()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    INSERT INTO public.user_roles (company_id, profile_id, role_id)
    SELECT NEW.company_id, NEW.id, r.id
    FROM public.roles r
    WHERE r.company_id = NEW.company_id
      AND r.code = CASE NEW.user_type
            WHEN 'general_manager' THEN 'super_admin'
            WHEN 'manager' THEN 'manager'
            WHEN 'merchant' THEN 'merchant'
            WHEN 'representative' THEN 'representative'
            ELSE 'employee' END
    ON CONFLICT DO NOTHING;
    RETURN NEW;
END;
$$;
CREATE TRIGGER trg_profiles_default_role
    AFTER INSERT ON public.profiles
    FOR EACH ROW EXECUTE FUNCTION public.assign_default_role();

-- الشحنات: رقم التتبع والتواريخ تلقائياً
CREATE OR REPLACE FUNCTION public.shipments_before_write()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    IF TG_OP = 'INSERT' THEN
        IF NEW.tracking_number IS NULL OR btrim(NEW.tracking_number) = '' THEN
            NEW.tracking_number := public.next_sequence_number(NEW.company_id, 'shipment', 'SH');
        END IF;
        NEW.barcode := COALESCE(NEW.barcode, NEW.tracking_number);
        NEW.current_branch_id := COALESCE(NEW.current_branch_id, NEW.branch_id);
    END IF;

    IF TG_OP = 'INSERT' OR NEW.status IS DISTINCT FROM OLD.status THEN
        CASE NEW.status
            WHEN 'picked_up' THEN NEW.picked_up_at := COALESCE(NEW.picked_up_at, now());
            WHEN 'out_for_delivery' THEN NEW.out_for_delivery_at := now();
            WHEN 'delivered' THEN
                NEW.delivered_at := COALESCE(NEW.delivered_at, now());
                IF NEW.cod_amount > 0 AND NEW.payment_status = 'pending' THEN
                    NEW.payment_status := 'collected';
                    NEW.cod_collected_amount := CASE WHEN COALESCE(NEW.cod_collected_amount, 0) = 0
                                                     THEN NEW.cod_amount ELSE NEW.cod_collected_amount END;
                    NEW.cod_collected_at := COALESCE(NEW.cod_collected_at, now());
                END IF;
            WHEN 'returned' THEN NEW.returned_at := COALESCE(NEW.returned_at, now());
            WHEN 'cancelled' THEN NEW.cancelled_at := COALESCE(NEW.cancelled_at, now());
            ELSE NULL;
        END CASE;
    END IF;
    RETURN NEW;
END;
$$;
CREATE TRIGGER trg_shipments_before_write
    BEFORE INSERT OR UPDATE ON public.shipments
    FOR EACH ROW EXECUTE FUNCTION public.shipments_before_write();

-- الشحنات: السجل، التتبع، تحديث الطلب، وإشعار التاجر والمندوب
CREATE OR REPLACE FUNCTION public.shipments_after_write()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_actor uuid;
    v_actor_name text;
    v_status_ar text;
    v_merchant_profile uuid;
    v_data jsonb;
BEGIN
    SELECT p.id, p.name INTO v_actor, v_actor_name FROM public.profiles p WHERE p.id = public.current_app_user_id();

    v_status_ar := CASE NEW.status
        WHEN 'created' THEN 'تم إنشاء الشحنة'
        WHEN 'pending_pickup' THEN 'بانتظار الاستلام من التاجر'
        WHEN 'picked_up' THEN 'تم استلام الشحنة من التاجر'
        WHEN 'at_facility' THEN 'الشحنة في المستودع'
        WHEN 'in_transit' THEN 'الشحنة في الطريق'
        WHEN 'out_for_delivery' THEN 'الشحنة خرجت للتوصيل'
        WHEN 'delivered' THEN 'تم تسليم الشحنة'
        WHEN 'partially_delivered' THEN 'تم تسليم الشحنة جزئياً'
        WHEN 'failed_delivery' THEN 'تعذّر تسليم الشحنة'
        WHEN 'rescheduled' THEN 'تمت إعادة جدولة الشحنة'
        WHEN 'on_hold' THEN 'الشحنة معلّقة'
        WHEN 'returning' THEN 'الشحنة في طريق الإرجاع'
        WHEN 'returned' THEN 'تم إرجاع الشحنة'
        WHEN 'cancelled' THEN 'تم إلغاء الشحنة'
        WHEN 'lost' THEN 'الشحنة مفقودة'
        WHEN 'damaged' THEN 'الشحنة تالفة'
        ELSE NEW.status END;

    v_data := jsonb_build_object(
        'shipment_id', NEW.id, 'tracking_number', NEW.tracking_number, 'status', NEW.status,
        'status_label', v_status_ar, 'recipient_name', NEW.recipient_name, 'cod_amount', NEW.cod_amount
    );

    IF TG_OP = 'INSERT' THEN
        INSERT INTO public.shipment_history (company_id, shipment_id, action_type, action_description, new_values, performed_by, performed_by_name)
        VALUES (NEW.company_id, NEW.id, 'created', v_status_ar, jsonb_build_object('status', NEW.status), v_actor, v_actor_name);

        INSERT INTO public.shipment_tracking (company_id, shipment_id, tracking_number, status, description, handled_by, handled_by_name, manifest_id)
        VALUES (NEW.company_id, NEW.id, NEW.tracking_number, NEW.status, v_status_ar, v_actor, v_actor_name, NEW.current_manifest_id);

        IF NEW.customer_id IS NOT NULL THEN
            UPDATE public.customers SET total_shipments = total_shipments + 1 WHERE id = NEW.customer_id;
        END IF;
        IF NEW.order_id IS NOT NULL THEN
            UPDATE public.orders SET shipment_id = NEW.id, status = 'processing'
            WHERE id = NEW.order_id AND shipment_id IS NULL;
        END IF;
        IF NEW.representative_id IS NOT NULL THEN
            PERFORM public.create_notification(NEW.company_id, NEW.representative_id, 'shipment.assigned', 'shipments',
                'شحنة جديدة مسندة إليك', 'تم إسناد الشحنة ' || NEW.tracking_number || ' إليك',
                v_data, 'shipment', NEW.id, 'high', v_actor);
        END IF;
        RETURN NULL;
    END IF;

    -- تغيّر الحالة
    IF NEW.status IS DISTINCT FROM OLD.status THEN
        INSERT INTO public.shipment_history (company_id, shipment_id, action_type, action_description, old_values, new_values, performed_by, performed_by_name)
        VALUES (NEW.company_id, NEW.id,
            CASE NEW.status WHEN 'delivered' THEN 'delivered' WHEN 'returned' THEN 'returned'
                            WHEN 'cancelled' THEN 'cancelled' ELSE 'status_changed' END,
            v_status_ar, jsonb_build_object('status', OLD.status), jsonb_build_object('status', NEW.status),
            v_actor, v_actor_name);

        INSERT INTO public.shipment_tracking (company_id, shipment_id, tracking_number, status, description, notes, handled_by, handled_by_name, manifest_id)
        VALUES (NEW.company_id, NEW.id, NEW.tracking_number, NEW.status, v_status_ar,
                COALESCE(NEW.failure_reason, NEW.cancellation_reason), v_actor, v_actor_name, NEW.current_manifest_id);

        -- مزامنة الطلب المرتبط
        IF NEW.order_id IS NOT NULL THEN
            UPDATE public.orders
            SET status = CASE
                    WHEN NEW.status IN ('delivered', 'partially_delivered') THEN 'delivered'
                    WHEN NEW.status = 'returned' THEN 'returned'
                    WHEN NEW.status = 'cancelled' THEN 'cancelled'
                    WHEN NEW.status IN ('picked_up', 'at_facility', 'in_transit', 'out_for_delivery', 'rescheduled', 'failed_delivery', 'returning') THEN 'shipped'
                    ELSE status END,
                actual_delivery_date = CASE WHEN NEW.status = 'delivered' THEN CURRENT_DATE ELSE actual_delivery_date END,
                payment_status = CASE WHEN NEW.status = 'delivered' AND payment_method = 'cash_on_delivery' THEN 'paid' ELSE payment_status END
            WHERE id = NEW.order_id;
        END IF;

        -- عدادات العميل
        IF NEW.customer_id IS NOT NULL AND NEW.status = 'delivered' THEN
            UPDATE public.customers SET delivered_shipments = delivered_shipments + 1 WHERE id = NEW.customer_id;
        ELSIF NEW.customer_id IS NOT NULL AND NEW.status = 'returned' THEN
            UPDATE public.customers SET returned_shipments = returned_shipments + 1 WHERE id = NEW.customer_id;
        END IF;

        -- تسجيل مبلغ التحصيل على المندوب
        IF NEW.status = 'delivered' AND NEW.cod_collected_amount > 0
           AND NOT EXISTS (SELECT 1 FROM public.cod_collections c WHERE c.shipment_id = NEW.id AND c.status <> 'cancelled') THEN
            INSERT INTO public.cod_collections (company_id, shipment_id, representative_id, amount, currency_id, collected_at)
            VALUES (NEW.company_id, NEW.id, NEW.representative_id, NEW.cod_collected_amount, NEW.currency_id, COALESCE(NEW.cod_collected_at, now()));
        END IF;

        -- إشعار التاجر
        SELECT m.profile_id INTO v_merchant_profile FROM public.merchants m WHERE m.id = NEW.merchant_id;
        IF v_merchant_profile IS NOT NULL
           AND NEW.status IN ('picked_up', 'out_for_delivery', 'delivered', 'partially_delivered',
                              'failed_delivery', 'returned', 'cancelled', 'lost', 'damaged') THEN
            PERFORM public.create_notification(NEW.company_id, v_merchant_profile, 'shipment.' || NEW.status, 'shipments',
                v_status_ar, 'الشحنة ' || NEW.tracking_number || ' - ' || NEW.recipient_name,
                v_data, 'shipment', NEW.id,
                CASE WHEN NEW.status IN ('lost', 'damaged', 'failed_delivery') THEN 'high' ELSE 'normal' END, v_actor);
        END IF;

        -- إشعار المندوب عند الإلغاء أو التعليق
        IF NEW.representative_id IS NOT NULL AND NEW.status IN ('cancelled', 'on_hold')
           AND NEW.representative_id IS DISTINCT FROM v_actor THEN
            PERFORM public.create_notification(NEW.company_id, NEW.representative_id, 'shipment.' || NEW.status, 'shipments',
                v_status_ar, 'الشحنة ' || NEW.tracking_number, v_data, 'shipment', NEW.id, 'high', v_actor);
        END IF;
    END IF;

    -- تغيّر المندوب
    IF NEW.representative_id IS DISTINCT FROM OLD.representative_id THEN
        INSERT INTO public.shipment_history (company_id, shipment_id, action_type, action_description, old_values, new_values, performed_by, performed_by_name)
        VALUES (NEW.company_id, NEW.id, 'assigned', 'تغيير المندوب المسؤول',
                jsonb_build_object('representative_id', OLD.representative_id),
                jsonb_build_object('representative_id', NEW.representative_id), v_actor, v_actor_name);
        IF NEW.representative_id IS NOT NULL THEN
            PERFORM public.create_notification(NEW.company_id, NEW.representative_id, 'shipment.assigned', 'shipments',
                'شحنة جديدة مسندة إليك', 'تم إسناد الشحنة ' || NEW.tracking_number || ' إليك',
                v_data, 'shipment', NEW.id, 'high', v_actor);
        END IF;
    END IF;

    -- النقل بين الفروع
    IF NEW.current_branch_id IS DISTINCT FROM OLD.current_branch_id THEN
        INSERT INTO public.shipment_history (company_id, shipment_id, action_type, action_description, old_values, new_values, performed_by, performed_by_name)
        VALUES (NEW.company_id, NEW.id, 'transferred', 'نقل الشحنة إلى فرع آخر',
                jsonb_build_object('branch_id', OLD.current_branch_id),
                jsonb_build_object('branch_id', NEW.current_branch_id), v_actor, v_actor_name);
    END IF;
    RETURN NULL;
END;
$$;
CREATE TRIGGER trg_shipments_after_write
    AFTER INSERT OR UPDATE ON public.shipments
    FOR EACH ROW EXECUTE FUNCTION public.shipments_after_write();

-- محاولة توصيل جديدة تزيد عداد المحاولات
CREATE OR REPLACE FUNCTION public.delivery_attempts_after_insert()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    UPDATE public.shipments
    SET attempts_count = GREATEST(attempts_count, NEW.attempt_number),
        failure_reason = CASE WHEN NEW.result IN ('failed', 'refused') THEN COALESCE(NEW.failure_reason, failure_reason) ELSE failure_reason END,
        scheduled_delivery_at = COALESCE(NEW.rescheduled_to, scheduled_delivery_at)
    WHERE id = NEW.shipment_id;
    RETURN NULL;
END;
$$;
CREATE TRIGGER trg_delivery_attempts_after_insert
    AFTER INSERT ON public.delivery_attempts
    FOR EACH ROW EXECUTE FUNCTION public.delivery_attempts_after_insert();

-- إجماليات المانيفست تُحدَّث تلقائياً
CREATE OR REPLACE FUNCTION public.manifest_items_sync()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_manifest uuid;
BEGIN
    FOREACH v_manifest IN ARRAY ARRAY[
        CASE WHEN TG_OP <> 'INSERT' THEN OLD.manifest_id END,
        CASE WHEN TG_OP <> 'DELETE' THEN NEW.manifest_id END
    ] LOOP
        CONTINUE WHEN v_manifest IS NULL;
        UPDATE public.manifests m
        SET total_shipments = t.cnt, total_amount = t.amount, total_weight = t.weight
        FROM (
            SELECT count(*) AS cnt, COALESCE(sum(mi.amount), 0) AS amount, COALESCE(sum(s.weight_kg), 0) AS weight
            FROM public.manifest_items mi
            JOIN public.shipments s ON s.id = mi.shipment_id
            WHERE mi.manifest_id = v_manifest
        ) t
        WHERE m.id = v_manifest;
    END LOOP;

    IF TG_OP = 'INSERT' THEN
        UPDATE public.shipments SET current_manifest_id = NEW.manifest_id WHERE id = NEW.shipment_id;
    ELSIF TG_OP = 'DELETE' THEN
        UPDATE public.shipments SET current_manifest_id = NULL
        WHERE id = OLD.shipment_id AND current_manifest_id = OLD.manifest_id;
    END IF;
    RETURN NULL;
END;
$$;
CREATE TRIGGER trg_manifest_items_sync
    AFTER INSERT OR UPDATE OR DELETE ON public.manifest_items
    FOR EACH ROW EXECUTE FUNCTION public.manifest_items_sync();

-- حركة المحفظة تحدّث الرصيد
CREATE OR REPLACE FUNCTION public.wallet_transactions_apply()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_frozen boolean;
BEGIN
    SELECT is_frozen INTO v_frozen FROM public.merchant_wallets WHERE id = NEW.wallet_id FOR UPDATE;
    IF v_frozen AND NEW.direction = 'debit' THEN
        RAISE EXCEPTION 'المحفظة مجمّدة ولا يمكن السحب منها' USING ERRCODE = 'P0001';
    END IF;
    UPDATE public.merchant_wallets
    SET balance = balance + CASE NEW.direction WHEN 'credit' THEN NEW.amount ELSE -NEW.amount END
    WHERE id = NEW.wallet_id
    RETURNING balance INTO NEW.balance_after;
    RETURN NEW;
END;
$$;
CREATE TRIGGER trg_wallet_transactions_apply
    BEFORE INSERT ON public.wallet_transactions
    FOR EACH ROW EXECUTE FUNCTION public.wallet_transactions_apply();

-- رصيد الإجازات يتبع حالة الطلب
CREATE OR REPLACE FUNCTION public.leave_requests_sync_balance()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    IF TG_OP <> 'INSERT' AND OLD.status IN ('pending', 'approved') THEN
        UPDATE public.leave_balances
        SET pending = GREATEST(pending - CASE WHEN OLD.status = 'pending' THEN OLD.days ELSE 0 END, 0),
            used = GREATEST(used - CASE WHEN OLD.status = 'approved' THEN OLD.days ELSE 0 END, 0)
        WHERE employee_id = OLD.employee_id AND leave_type_id = OLD.leave_type_id
          AND year = EXTRACT(year FROM OLD.start_date)::integer;
    END IF;
    IF TG_OP <> 'DELETE' AND NEW.status IN ('pending', 'approved') THEN
        UPDATE public.leave_balances
        SET pending = pending + CASE WHEN NEW.status = 'pending' THEN NEW.days ELSE 0 END,
            used = used + CASE WHEN NEW.status = 'approved' THEN NEW.days ELSE 0 END
        WHERE employee_id = NEW.employee_id AND leave_type_id = NEW.leave_type_id
          AND year = EXTRACT(year FROM NEW.start_date)::integer;
    END IF;
    RETURN NULL;
END;
$$;
CREATE TRIGGER trg_leave_requests_sync_balance
    AFTER INSERT OR DELETE OR UPDATE OF status, days, start_date, leave_type_id ON public.leave_requests
    FOR EACH ROW EXECUTE FUNCTION public.leave_requests_sync_balance();

-- إشعارات طلبات الموظفين (إجازة، استئذان، سلفة، إضافي، استقالة، تصحيح حضور)
CREATE OR REPLACE FUNCTION public.notify_request_status()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_new jsonb := to_jsonb(NEW);
    v_employee uuid := (v_new ->> 'employee_id')::uuid;
    v_company uuid := (v_new ->> 'company_id')::uuid;
    v_status text := v_new ->> 'status';
    v_label text;
    v_category text;
    v_emp_name text;
    v_manager uuid;
    v_actor uuid;
    v_data jsonb;
BEGIN
    IF TG_OP = 'UPDATE' AND v_status IS NOT DISTINCT FROM (to_jsonb(OLD) ->> 'status') THEN
        RETURN NULL;
    END IF;

    v_label := CASE TG_TABLE_NAME
        WHEN 'leave_requests' THEN 'طلب الإجازة'
        WHEN 'hourly_leaves' THEN 'طلب الاستئذان'
        WHEN 'advance_requests' THEN 'طلب السلفة'
        WHEN 'overtime_requests' THEN 'طلب العمل الإضافي'
        WHEN 'resignations' THEN 'طلب الاستقالة'
        WHEN 'attendance_corrections' THEN 'طلب تصحيح الحضور'
        ELSE 'الطلب' END;
    v_category := CASE TG_TABLE_NAME
        WHEN 'leave_requests' THEN 'leaves' WHEN 'hourly_leaves' THEN 'leaves'
        WHEN 'attendance_corrections' THEN 'attendance' WHEN 'advance_requests' THEN 'payroll'
        ELSE 'requests' END;

    SELECT e.name, e.manager_id INTO v_emp_name, v_manager FROM public.employees e WHERE e.id = v_employee;
    SELECT p.id INTO v_actor FROM public.profiles p WHERE p.id = public.current_app_user_id();
    v_data := jsonb_build_object('request_id', v_new ->> 'id', 'request_type', TG_TABLE_NAME,
                                 'status', v_status, 'employee_name', v_emp_name);

    IF TG_OP = 'INSERT' THEN
        IF v_status = 'pending' AND v_manager IS NOT NULL THEN
            PERFORM public.create_notification(v_company, v_manager, TG_TABLE_NAME || '.submitted', 'approvals',
                v_label || ' بانتظار اعتمادك', 'قدّم ' || COALESCE(v_emp_name, 'موظف') || ' ' || v_label,
                v_data, TG_TABLE_NAME, (v_new ->> 'id')::uuid, 'normal', v_actor);
        END IF;
    ELSIF v_status IN ('approved', 'rejected', 'cancelled', 'active', 'completed') THEN
        PERFORM public.create_notification(v_company, v_employee, TG_TABLE_NAME || '.' || v_status, v_category,
            CASE v_status WHEN 'approved' THEN 'تم اعتماد ' || v_label
                          WHEN 'rejected' THEN 'تم رفض ' || v_label
                          WHEN 'cancelled' THEN 'تم إلغاء ' || v_label
                          ELSE 'تحديث على ' || v_label END,
            COALESCE(NULLIF(v_new ->> 'rejection_reason', ''), 'اضغط لعرض التفاصيل'),
            v_data, TG_TABLE_NAME, (v_new ->> 'id')::uuid, 'normal', v_actor);
    END IF;
    RETURN NULL;
END;
$$;

-- إشعار الموظف عند صرف راتبه
CREATE OR REPLACE FUNCTION public.notify_salary_paid()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    IF NEW.status = 'paid' AND (TG_OP = 'INSERT' OR OLD.status IS DISTINCT FROM 'paid') THEN
        PERFORM public.create_notification(NEW.company_id, NEW.employee_id, 'payroll.paid', 'payroll',
            'تم صرف راتبك', 'تم صرف راتب الفترة من ' || NEW.period_start || ' إلى ' || NEW.period_end,
            jsonb_build_object('salary_payment_id', NEW.id, 'net_salary', NEW.net_salary,
                               'period_start', NEW.period_start, 'period_end', NEW.period_end),
            'salary_payment', NEW.id);
    END IF;
    RETURN NULL;
END;
$$;
CREATE TRIGGER trg_salary_payments_notify
    AFTER INSERT OR UPDATE OF status ON public.salary_payments
    FOR EACH ROW EXECUTE FUNCTION public.notify_salary_paid();

-- إشعار عند إسناد مهمة
CREATE OR REPLACE FUNCTION public.notify_task_assigned()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    IF NEW.assigned_to IS NOT NULL AND (TG_OP = 'INSERT' OR NEW.assigned_to IS DISTINCT FROM OLD.assigned_to) THEN
        PERFORM public.create_notification(NEW.company_id, NEW.assigned_to, 'task.assigned', 'tasks',
            'مهمة جديدة', NEW.title, jsonb_build_object('task_id', NEW.id, 'title', NEW.title, 'due_date', NEW.due_date),
            'task', NEW.id, NEW.priority, NEW.assigned_by);
    END IF;
    RETURN NULL;
END;
$$;
CREATE TRIGGER trg_tasks_notify
    AFTER INSERT OR UPDATE OF assigned_to ON public.tasks
    FOR EACH ROW EXECUTE FUNCTION public.notify_task_assigned();

-- نشر تعميم يرسل إشعاراً لكل المستهدفين
CREATE OR REPLACE FUNCTION public.notify_announcement_published()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    IF NEW.is_published AND NEW.send_push AND (TG_OP = 'INSERT' OR NOT OLD.is_published) THEN
        PERFORM public.create_notification(NEW.company_id, p.id, 'announcement.published', 'announcements',
            NEW.title, left(NEW.body, 200), jsonb_build_object('announcement_id', NEW.id),
            'announcement', NEW.id, NEW.priority, NEW.created_by)
        FROM public.profiles p
        WHERE p.company_id = NEW.company_id AND p.is_active
          AND CASE NEW.audience
                WHEN 'all' THEN true
                WHEN 'employees' THEN p.user_type IN ('general_manager', 'manager', 'employee')
                WHEN 'representatives' THEN p.user_type = 'representative'
                WHEN 'merchants' THEN p.user_type = 'merchant'
                WHEN 'branch' THEN p.branch_id = NEW.branch_id
                WHEN 'department' THEN p.department_id = NEW.department_id
                WHEN 'role' THEN EXISTS (SELECT 1 FROM public.user_roles ur WHERE ur.profile_id = p.id AND ur.role_id = NEW.role_id)
                ELSE false END;
    END IF;
    RETURN NULL;
END;
$$;
CREATE TRIGGER trg_announcements_notify
    AFTER INSERT OR UPDATE OF is_published ON public.announcements
    FOR EACH ROW EXECUTE FUNCTION public.notify_announcement_published();

-- إشعار صاحب التسوية عند اعتمادها أو صرفها
CREATE OR REPLACE FUNCTION public.notify_settlement_status()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_recipient uuid;
BEGIN
    IF NEW.status IS DISTINCT FROM OLD.status AND NEW.status IN ('approved', 'paid', 'rejected') THEN
        v_recipient := COALESCE(
            NEW.representative_id,
            (SELECT m.profile_id FROM public.merchants m WHERE m.id = NEW.merchant_id),
            NEW.profile_id);
        PERFORM public.create_notification(NEW.company_id, v_recipient, 'settlement.' || NEW.status, 'finance',
            CASE NEW.status WHEN 'approved' THEN 'تم اعتماد التسوية'
                            WHEN 'paid' THEN 'تم صرف التسوية' ELSE 'تم رفض التسوية' END,
            'التسوية رقم ' || NEW.settlement_number,
            jsonb_build_object('settlement_id', NEW.id, 'settlement_number', NEW.settlement_number, 'net_amount', NEW.net_amount),
            'settlement', NEW.id);
    END IF;
    RETURN NULL;
END;
$$;
CREATE TRIGGER trg_settlements_notify
    AFTER UPDATE OF status ON public.settlements
    FOR EACH ROW EXECUTE FUNCTION public.notify_settlement_status();


-- ============================================================================
-- 🌱 3.6 تجهيز كل شركة جديدة تلقائياً (أدوار + صلاحيات + حالات شحن + ترقيم)
-- ============================================================================
CREATE OR REPLACE FUNCTION public.seed_company_defaults(p_company_id uuid)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    -- الأدوار الأساسية
    INSERT INTO public.roles (company_id, code, name_ar, name_en, description, level, is_system, is_default)
    VALUES
        (p_company_id, 'super_admin',        'المدير العام',            'Super Admin',         'صلاحيات كاملة على النظام', 100, true, false),
        (p_company_id, 'manager',            'مدير',                    'Manager',             'كل شيء عدا إعدادات النظام والأمان', 80, true, false),
        (p_company_id, 'hr_manager',         'مدير الموارد البشرية',     'HR Manager',          'الموظفون والحضور والرواتب والتوظيف', 70, true, false),
        (p_company_id, 'operations_manager', 'مدير العمليات',           'Operations Manager',  'الشحنات والمندوبون والأسطول', 70, true, false),
        (p_company_id, 'accountant',         'محاسب',                   'Accountant',          'التسويات والتحصيل والفواتير والرواتب', 60, true, false),
        (p_company_id, 'dispatcher',         'موزّع الشحنات',            'Dispatcher',          'إسناد الشحنات ومتابعة المندوبين', 50, true, false),
        (p_company_id, 'customer_service',   'خدمة العملاء',            'Customer Service',    'متابعة الشحنات والتذاكر', 40, true, false),
        (p_company_id, 'representative',     'مندوب توصيل',             'Delivery Representative', 'تطبيق المندوب', 20, true, false),
        (p_company_id, 'merchant',           'تاجر',                    'Merchant',            'بوابة التاجر', 20, true, false),
        (p_company_id, 'employee',           'موظف',                    'Employee',            'الخدمة الذاتية للموظف', 10, true, true)
    ON CONFLICT (company_id, code) DO NOTHING;

    -- صلاحيات حسب الوحدة كاملة
    INSERT INTO public.role_permissions (company_id, role_id, permission_id, data_scope)
    SELECT p_company_id, r.id, p.id, 'all'
    FROM (VALUES
        ('super_admin', '*'),
        ('manager', 'core'),
        ('manager', 'hr'),
        ('manager', 'payroll'),
        ('manager', 'recruitment'),
        ('manager', 'operations'),
        ('manager', 'fleet'),
        ('manager', 'finance'),
        ('manager', 'reports'),
        ('manager', 'communication'),
        ('hr_manager', 'hr'),
        ('hr_manager', 'payroll'),
        ('hr_manager', 'recruitment'),
        ('hr_manager', 'communication'),
        ('operations_manager', 'operations'),
        ('operations_manager', 'fleet'),
        ('operations_manager', 'communication'),
        ('accountant', 'finance'),
        ('accountant', 'payroll')
    ) g(role_code, module)
    JOIN public.roles r ON r.company_id = p_company_id AND r.code = g.role_code
    JOIN public.permissions p ON (g.module = '*' OR p.module = g.module)
    ON CONFLICT (role_id, permission_id) DO NOTHING;

    -- صلاحيات محددة لكل دور
    INSERT INTO public.role_permissions (company_id, role_id, permission_id, data_scope)
    SELECT p_company_id, r.id, p.id, g.scope
    FROM (VALUES
        ('hr_manager', 'dashboard', ARRAY['view', 'view_analytics'], 'all'),
        ('hr_manager', 'branches', ARRAY['view'], 'all'),
        ('hr_manager', 'departments', ARRAY['view', 'create', 'update', 'delete', 'export'], 'all'),
        ('hr_manager', 'grades', ARRAY['view', 'create', 'update', 'delete'], 'all'),
        ('hr_manager', 'job_titles', ARRAY['view', 'create', 'update', 'delete'], 'all'),
        ('hr_manager', 'reports_hr', ARRAY['view', 'export'], 'all'),
        ('hr_manager', 'reports_payroll', ARRAY['view', 'export'], 'all'),
        ('hr_manager', 'users', ARRAY['view', 'create', 'update', 'activate'], 'all'),
        ('operations_manager', 'dashboard', ARRAY['view', 'view_analytics'], 'all'),
        ('operations_manager', 'branches', ARRAY['view'], 'all'),
        ('operations_manager', 'reports_operations', ARRAY['view', 'export'], 'all'),
        ('operations_manager', 'cod', ARRAY['view', 'export'], 'all'),
        ('operations_manager', 'cash_handovers', ARRAY['view'], 'all'),
        ('operations_manager', 'settlements', ARRAY['view'], 'all'),
        ('operations_manager', 'attendance', ARRAY['view', 'view_all'], 'all'),
        ('operations_manager', 'employees', ARRAY['view'], 'all'),
        ('accountant', 'dashboard', ARRAY['view'], 'all'),
        ('accountant', 'reports_finance', ARRAY['view', 'export'], 'all'),
        ('accountant', 'reports_payroll', ARRAY['view', 'export'], 'all'),
        ('accountant', 'merchants', ARRAY['view', 'view_balance', 'export'], 'all'),
        ('accountant', 'representatives', ARRAY['view'], 'all'),
        ('accountant', 'shipments', ARRAY['view', 'view_all', 'export'], 'all'),
        ('accountant', 'employees', ARRAY['view', 'view_salary'], 'all'),
        ('accountant', 'returns', ARRAY['view'], 'all'),
        ('accountant', 'notifications', ARRAY['view'], 'all'),
        ('dispatcher', 'dashboard', ARRAY['view'], 'branch'),
        ('dispatcher', 'shipments', ARRAY['view', 'create', 'update', 'assign', 'print', 'export', 'update_status', 'reschedule', 'bulk_update'], 'branch'),
        ('dispatcher', 'manifests', ARRAY['view', 'create', 'update', 'delete', 'export', 'print', 'assign', 'close'], 'branch'),
        ('dispatcher', 'pickup_requests', ARRAY['view', 'create', 'update', 'assign', 'cancel'], 'branch'),
        ('dispatcher', 'representatives', ARRAY['view', 'track', 'view_performance'], 'branch'),
        ('dispatcher', 'merchants', ARRAY['view'], 'branch'),
        ('dispatcher', 'customers', ARRAY['view', 'create', 'update'], 'branch'),
        ('dispatcher', 'returns', ARRAY['view', 'create', 'update'], 'branch'),
        ('dispatcher', 'shipment_tracking', ARRAY['view', 'create'], 'branch'),
        ('dispatcher', 'proof_of_delivery', ARRAY['view'], 'branch'),
        ('dispatcher', 'delivery_zones', ARRAY['view'], 'all'),
        ('dispatcher', 'service_types', ARRAY['view'], 'all'),
        ('dispatcher', 'shipment_statuses', ARRAY['view'], 'all'),
        ('dispatcher', 'vehicles', ARRAY['view'], 'branch'),
        ('dispatcher', 'support_tickets', ARRAY['view', 'create', 'update'], 'branch'),
        ('dispatcher', 'notifications', ARRAY['view'], 'own'),
        ('customer_service', 'dashboard', ARRAY['view'], 'all'),
        ('customer_service', 'shipments', ARRAY['view', 'view_all', 'update_status', 'reschedule'], 'all'),
        ('customer_service', 'shipment_tracking', ARRAY['view'], 'all'),
        ('customer_service', 'orders', ARRAY['view'], 'all'),
        ('customer_service', 'customers', ARRAY['view', 'create', 'update'], 'all'),
        ('customer_service', 'merchants', ARRAY['view'], 'all'),
        ('customer_service', 'returns', ARRAY['view', 'create'], 'all'),
        ('customer_service', 'support_tickets', ARRAY['view', 'create', 'update', 'assign', 'close'], 'all'),
        ('customer_service', 'notifications', ARRAY['view', 'send'], 'all'),
        ('representative', 'dashboard', ARRAY['view'], 'own'),
        ('representative', 'shipments', ARRAY['view', 'update_status', 'reschedule'], 'own'),
        ('representative', 'manifests', ARRAY['view'], 'own'),
        ('representative', 'proof_of_delivery', ARRAY['view', 'create'], 'own'),
        ('representative', 'cod', ARRAY['view', 'collect'], 'own'),
        ('representative', 'cash_handovers', ARRAY['view', 'create'], 'own'),
        ('representative', 'shipment_tracking', ARRAY['view', 'create'], 'own'),
        ('representative', 'returns', ARRAY['view', 'create'], 'own'),
        ('representative', 'pickup_requests', ARRAY['view', 'update'], 'own'),
        ('representative', 'settlements', ARRAY['view'], 'own'),
        ('representative', 'attendance', ARRAY['view', 'create'], 'own'),
        ('representative', 'leave_requests', ARRAY['view', 'create', 'cancel'], 'own'),
        ('representative', 'fuel_logs', ARRAY['view', 'create'], 'own'),
        ('representative', 'notifications', ARRAY['view'], 'own'),
        ('representative', 'support_tickets', ARRAY['view', 'create'], 'own'),
        ('representative', 'announcements', ARRAY['view'], 'all'),
        ('merchant', 'dashboard', ARRAY['view'], 'own'),
        ('merchant', 'orders', ARRAY['view', 'create', 'update', 'export', 'import', 'cancel'], 'own'),
        ('merchant', 'shipments', ARRAY['view', 'create', 'export', 'import', 'print', 'cancel'], 'own'),
        ('merchant', 'shipment_tracking', ARRAY['view'], 'own'),
        ('merchant', 'returns', ARRAY['view'], 'own'),
        ('merchant', 'settlements', ARRAY['view', 'export', 'print'], 'own'),
        ('merchant', 'invoices', ARRAY['view', 'print'], 'own'),
        ('merchant', 'wallets', ARRAY['view'], 'own'),
        ('merchant', 'cod', ARRAY['view'], 'own'),
        ('merchant', 'pickup_requests', ARRAY['view', 'create', 'cancel'], 'own'),
        ('merchant', 'customers', ARRAY['view', 'create', 'update'], 'own'),
        ('merchant', 'proof_of_delivery', ARRAY['view'], 'own'),
        ('merchant', 'api_keys', ARRAY['view', 'create', 'delete'], 'own'),
        ('merchant', 'webhooks', ARRAY['view', 'create', 'update', 'delete'], 'own'),
        ('merchant', 'support_tickets', ARRAY['view', 'create'], 'own'),
        ('merchant', 'notifications', ARRAY['view'], 'own'),
        ('merchant', 'service_types', ARRAY['view'], 'all'),
        ('merchant', 'delivery_zones', ARRAY['view'], 'all'),
        ('employee', 'dashboard', ARRAY['view'], 'own'),
        ('employee', 'attendance', ARRAY['view', 'create'], 'own'),
        ('employee', 'leave_requests', ARRAY['view', 'create', 'cancel'], 'own'),
        ('employee', 'leave_balances', ARRAY['view'], 'own'),
        ('employee', 'hourly_leaves', ARRAY['view', 'create'], 'own'),
        ('employee', 'overtime', ARRAY['view', 'create'], 'own'),
        ('employee', 'advances', ARRAY['view', 'create'], 'own'),
        ('employee', 'expenses', ARRAY['view', 'create'], 'own'),
        ('employee', 'salary_payments', ARRAY['view', 'print'], 'own'),
        ('employee', 'tasks', ARRAY['view', 'update'], 'own'),
        ('employee', 'announcements', ARRAY['view'], 'all'),
        ('employee', 'holidays', ARRAY['view'], 'all'),
        ('employee', 'resignations', ARRAY['view', 'create'], 'own'),
        ('employee', 'training', ARRAY['view'], 'own'),
        ('employee', 'performance', ARRAY['view'], 'own'),
        ('employee', 'employee_assets', ARRAY['view'], 'own'),
        ('employee', 'disciplinary', ARRAY['view'], 'own'),
        ('employee', 'contracts', ARRAY['view'], 'own'),
        ('employee', 'notifications', ARRAY['view'], 'own'),
        ('employee', 'support_tickets', ARRAY['view', 'create'], 'own')
    ) g(role_code, resource, actions, scope)
    JOIN public.roles r ON r.company_id = p_company_id AND r.code = g.role_code
    JOIN public.permissions p ON p.resource = g.resource AND p.action = ANY(g.actions)
    ON CONFLICT (role_id, permission_id) DO NOTHING;

    -- حالات الشحن الأساسية
    INSERT INTO public.shipment_statuses
        (company_id, status_code, status_name, status_name_en, category, is_final, requires_action, action_type, notify_customer, notify_merchant, color, sort_order, is_system)
    VALUES
        (p_company_id, 'created',             'تم الإنشاء',            'Created',             'pending',     false, true,  'pickup',     false, false, '#6B7280', 10,  true),
        (p_company_id, 'pending_pickup',      'بانتظار الاستلام',       'Pending Pickup',      'pending',     false, true,  'pickup',     false, false, '#9CA3AF', 20,  true),
        (p_company_id, 'picked_up',           'تم الاستلام من التاجر',  'Picked Up',           'in_progress', false, false, 'none',       false, true,  '#3B82F6', 30,  true),
        (p_company_id, 'at_facility',         'في المستودع',           'At Facility',         'in_progress', false, false, 'none',       false, false, '#6366F1', 40,  true),
        (p_company_id, 'in_transit',          'في الطريق',             'In Transit',          'in_progress', false, false, 'none',       false, false, '#8B5CF6', 50,  true),
        (p_company_id, 'out_for_delivery',    'خرجت للتوصيل',          'Out for Delivery',    'in_progress', false, true,  'delivery',   true,  true,  '#F59E0B', 60,  true),
        (p_company_id, 'delivered',           'تم التسليم',            'Delivered',           'completed',   true,  false, 'none',       true,  true,  '#10B981', 70,  true),
        (p_company_id, 'partially_delivered', 'تسليم جزئي',            'Partially Delivered', 'completed',   true,  true,  'return',     true,  true,  '#84CC16', 80,  true),
        (p_company_id, 'failed_delivery',     'تعذّر التسليم',          'Failed Delivery',     'failed',      false, true,  'reschedule', true,  true,  '#EF4444', 90,  true),
        (p_company_id, 'rescheduled',         'مؤجلة',                 'Rescheduled',         'in_progress', false, true,  'delivery',   true,  true,  '#F97316', 100, true),
        (p_company_id, 'on_hold',             'معلّقة',                 'On Hold',             'pending',     false, true,  'call',       false, true,  '#A855F7', 110, true),
        (p_company_id, 'returning',           'في طريق الإرجاع',       'Returning',           'returned',    false, true,  'return',     false, true,  '#F43F5E', 120, true),
        (p_company_id, 'returned',            'تم الإرجاع للتاجر',      'Returned',            'returned',    true,  false, 'none',       false, true,  '#BE123C', 130, true),
        (p_company_id, 'cancelled',           'ملغاة',                 'Cancelled',           'cancelled',   true,  false, 'none',       false, true,  '#374151', 140, true),
        (p_company_id, 'lost',                'مفقودة',                'Lost',                'failed',      true,  true,  'call',       false, true,  '#7F1D1D', 150, true),
        (p_company_id, 'damaged',             'تالفة',                 'Damaged',             'failed',      true,  true,  'call',       false, true,  '#991B1B', 160, true)
    ON CONFLICT (company_id, status_code) DO NOTHING;

    -- بادئات الترقيم
    INSERT INTO public.number_sequences (company_id, sequence_key, prefix, padding)
    VALUES
        (p_company_id, 'shipment', 'SH', 7), (p_company_id, 'order', 'ORD', 6),
        (p_company_id, 'manifest', 'MNF', 5), (p_company_id, 'settlement', 'STL', 5),
        (p_company_id, 'invoice', 'INV', 5), (p_company_id, 'payment', 'PAY', 6),
        (p_company_id, 'return', 'RTN', 6), (p_company_id, 'pickup_request', 'PKP', 6),
        (p_company_id, 'cash_handover', 'CSH', 6), (p_company_id, 'ticket', 'TKT', 6),
        (p_company_id, 'employee', 'EMP', 4)
    ON CONFLICT (company_id, sequence_key) DO NOTHING;
END;
$$;

CREATE OR REPLACE FUNCTION public.companies_after_insert()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    PERFORM set_config('app.skip_audit', 'on', true);
    PERFORM public.seed_company_defaults(NEW.id);
    PERFORM set_config('app.skip_audit', 'off', true);
    RETURN NULL;
END;
$$;
CREATE TRIGGER trg_companies_seed_defaults
    AFTER INSERT ON public.companies
    FOR EACH ROW EXECUTE FUNCTION public.companies_after_insert();

-- ============================================================================
-- 🌍 3.7 البيانات الأساسية
-- ============================================================================
INSERT INTO public.languages (code, name_ar, name_en, is_rtl) VALUES
    ('ar', 'العربية', 'Arabic', true),
    ('en', 'الإنجليزية', 'English', false),
    ('ur', 'الأردية', 'Urdu', true),
    ('hi', 'الهندية', 'Hindi', false),
    ('bn', 'البنغالية', 'Bengali', false),
    ('tr', 'التركية', 'Turkish', false),
    ('fr', 'الفرنسية', 'French', false)
ON CONFLICT (code) DO NOTHING;

INSERT INTO public.currencies (code, name_ar, name_en, symbol, symbol_native, decimal_digits) VALUES
    ('SAR', 'ريال سعودي', 'Saudi Riyal', 'SAR', 'ر.س', 2),
    ('AED', 'درهم إماراتي', 'UAE Dirham', 'AED', 'د.إ', 2),
    ('KWD', 'دينار كويتي', 'Kuwaiti Dinar', 'KWD', 'د.ك', 3),
    ('QAR', 'ريال قطري', 'Qatari Riyal', 'QAR', 'ر.ق', 2),
    ('BHD', 'دينار بحريني', 'Bahraini Dinar', 'BHD', 'د.ب', 3),
    ('OMR', 'ريال عماني', 'Omani Rial', 'OMR', 'ر.ع', 3),
    ('YER', 'ريال يمني', 'Yemeni Rial', 'YER', 'ر.ي', 2),
    ('IQD', 'دينار عراقي', 'Iraqi Dinar', 'IQD', 'د.ع', 0),
    ('JOD', 'دينار أردني', 'Jordanian Dinar', 'JOD', 'د.أ', 3),
    ('SYP', 'ليرة سورية', 'Syrian Pound', 'SYP', 'ل.س', 2),
    ('LBP', 'ليرة لبنانية', 'Lebanese Pound', 'LBP', 'ل.ل', 2),
    ('ILS', 'شيكل', 'Israeli New Shekel', 'ILS', '₪', 2),
    ('EGP', 'جنيه مصري', 'Egyptian Pound', 'EGP', 'ج.م', 2),
    ('SDG', 'جنيه سوداني', 'Sudanese Pound', 'SDG', 'ج.س', 2),
    ('LYD', 'دينار ليبي', 'Libyan Dinar', 'LYD', 'د.ل', 3),
    ('TND', 'دينار تونسي', 'Tunisian Dinar', 'TND', 'د.ت', 3),
    ('DZD', 'دينار جزائري', 'Algerian Dinar', 'DZD', 'د.ج', 2),
    ('MAD', 'درهم مغربي', 'Moroccan Dirham', 'MAD', 'د.م', 2),
    ('MRU', 'أوقية موريتانية', 'Mauritanian Ouguiya', 'MRU', 'أ.م', 2),
    ('TRY', 'ليرة تركية', 'Turkish Lira', 'TRY', '₺', 2),
    ('USD', 'دولار أمريكي', 'US Dollar', '$', '$', 2),
    ('EUR', 'يورو', 'Euro', '€', '€', 2),
    ('GBP', 'جنيه إسترليني', 'British Pound', '£', '£', 2)
ON CONFLICT (code) DO NOTHING;

INSERT INTO public.countries (code, code3, name_ar, name_en, phone_code, continent, region) VALUES
    ('SA', 'SAU', 'السعودية', 'Saudi Arabia', '+966', 'Asia', 'GCC'),
    ('AE', 'ARE', 'الإمارات', 'United Arab Emirates', '+971', 'Asia', 'GCC'),
    ('KW', 'KWT', 'الكويت', 'Kuwait', '+965', 'Asia', 'GCC'),
    ('QA', 'QAT', 'قطر', 'Qatar', '+974', 'Asia', 'GCC'),
    ('BH', 'BHR', 'البحرين', 'Bahrain', '+973', 'Asia', 'GCC'),
    ('OM', 'OMN', 'عُمان', 'Oman', '+968', 'Asia', 'GCC'),
    ('YE', 'YEM', 'اليمن', 'Yemen', '+967', 'Asia', 'Middle East'),
    ('IQ', 'IRQ', 'العراق', 'Iraq', '+964', 'Asia', 'Middle East'),
    ('JO', 'JOR', 'الأردن', 'Jordan', '+962', 'Asia', 'Middle East'),
    ('SY', 'SYR', 'سوريا', 'Syria', '+963', 'Asia', 'Middle East'),
    ('LB', 'LBN', 'لبنان', 'Lebanon', '+961', 'Asia', 'Middle East'),
    ('PS', 'PSE', 'فلسطين', 'Palestine', '+970', 'Asia', 'Middle East'),
    ('EG', 'EGY', 'مصر', 'Egypt', '+20', 'Africa', 'North Africa'),
    ('SD', 'SDN', 'السودان', 'Sudan', '+249', 'Africa', 'North Africa'),
    ('LY', 'LBY', 'ليبيا', 'Libya', '+218', 'Africa', 'North Africa'),
    ('TN', 'TUN', 'تونس', 'Tunisia', '+216', 'Africa', 'North Africa'),
    ('DZ', 'DZA', 'الجزائر', 'Algeria', '+213', 'Africa', 'North Africa'),
    ('MA', 'MAR', 'المغرب', 'Morocco', '+212', 'Africa', 'North Africa'),
    ('MR', 'MRT', 'موريتانيا', 'Mauritania', '+222', 'Africa', 'North Africa'),
    ('TR', 'TUR', 'تركيا', 'Turkey', '+90', 'Asia', 'Middle East')
ON CONFLICT (code) DO NOTHING;

INSERT INTO public.subscription_plans (code, name_ar, name_en, max_employees, max_branches, max_representatives, max_shipments_per_month, included_modules, sort_order) VALUES
    ('free',       'المجانية',  'Free',       10,   1,    5,    500,   '["hr","attendance","leave","shipments"]'::jsonb, 10),
    ('starter',    'البداية',   'Starter',    50,   3,    25,   5000,  '["hr","attendance","leave","payroll","shipments","settlements"]'::jsonb, 20),
    ('business',   'الأعمال',   'Business',   250,  10,   150,  50000, '["hr","attendance","leave","payroll","recruitment","shipments","settlements","fleet","reports"]'::jsonb, 30),
    ('enterprise', 'المؤسسات',  'Enterprise', NULL, NULL, NULL, NULL,  '["*"]'::jsonb, 40)
ON CONFLICT (code) DO NOTHING;

-- ============================================================================
-- 🛡️ كتالوج الصلاحيات لكل مميزات النظام
-- ============================================================================
-- كتالوج الصلاحيات: (resource, action, description, resource_group, action_type, name_ar, name_en, module, is_sensitive, sort_order)
INSERT INTO public.permissions (resource, action, description, resource_group, action_type, name_ar, name_en, module, is_sensitive, sort_order) VALUES
    -- لوحة التحكم
    ('dashboard', 'view', 'عرض لوحة التحكم', 'dashboard', 'view', 'عرض لوحة التحكم', 'View Dashboard', 'core', false, 10),
    ('dashboard', 'view_analytics', 'عرض التحليلات المتقدمة', 'dashboard', 'view', 'عرض التحليلات المتقدمة', 'View Advanced Analytics', 'core', false, 20),
    -- بيانات الشركة
    ('company', 'view', 'عرض بيانات الشركة', 'company', 'view', 'عرض بيانات الشركة', 'View Company Profile', 'core', false, 30),
    ('company', 'update', 'تعديل بيانات الشركة', 'company', 'update', 'تعديل بيانات الشركة', 'Update Company Profile', 'core', false, 40),
    -- الفروع
    ('branches', 'view', 'عرض الفروع', 'branches', 'view', 'عرض الفروع', 'View Branches', 'core', false, 50),
    ('branches', 'create', 'إضافة الفروع', 'branches', 'create', 'إضافة الفروع', 'Create Branches', 'core', false, 60),
    ('branches', 'update', 'تعديل الفروع', 'branches', 'update', 'تعديل الفروع', 'Update Branches', 'core', false, 70),
    ('branches', 'delete', 'حذف الفروع', 'branches', 'delete', 'حذف الفروع', 'Delete Branches', 'core', false, 80),
    ('branches', 'export', 'تصدير الفروع', 'branches', 'export', 'تصدير الفروع', 'Export Branches', 'core', false, 90),
    -- الأقسام
    ('departments', 'view', 'عرض الأقسام', 'departments', 'view', 'عرض الأقسام', 'View Departments', 'core', false, 100),
    ('departments', 'create', 'إضافة الأقسام', 'departments', 'create', 'إضافة الأقسام', 'Create Departments', 'core', false, 110),
    ('departments', 'update', 'تعديل الأقسام', 'departments', 'update', 'تعديل الأقسام', 'Update Departments', 'core', false, 120),
    ('departments', 'delete', 'حذف الأقسام', 'departments', 'delete', 'حذف الأقسام', 'Delete Departments', 'core', false, 130),
    ('departments', 'export', 'تصدير الأقسام', 'departments', 'export', 'تصدير الأقسام', 'Export Departments', 'core', false, 140),
    -- الدرجات الوظيفية
    ('grades', 'view', 'عرض الدرجات الوظيفية', 'grades', 'view', 'عرض الدرجات الوظيفية', 'View Grades', 'core', false, 150),
    ('grades', 'create', 'إضافة الدرجات الوظيفية', 'grades', 'create', 'إضافة الدرجات الوظيفية', 'Create Grades', 'core', false, 160),
    ('grades', 'update', 'تعديل الدرجات الوظيفية', 'grades', 'update', 'تعديل الدرجات الوظيفية', 'Update Grades', 'core', false, 170),
    ('grades', 'delete', 'حذف الدرجات الوظيفية', 'grades', 'delete', 'حذف الدرجات الوظيفية', 'Delete Grades', 'core', false, 180),
    -- المسميات الوظيفية
    ('job_titles', 'view', 'عرض المسميات الوظيفية', 'job_titles', 'view', 'عرض المسميات الوظيفية', 'View Job Titles', 'core', false, 190),
    ('job_titles', 'create', 'إضافة المسميات الوظيفية', 'job_titles', 'create', 'إضافة المسميات الوظيفية', 'Create Job Titles', 'core', false, 200),
    ('job_titles', 'update', 'تعديل المسميات الوظيفية', 'job_titles', 'update', 'تعديل المسميات الوظيفية', 'Update Job Titles', 'core', false, 210),
    ('job_titles', 'delete', 'حذف المسميات الوظيفية', 'job_titles', 'delete', 'حذف المسميات الوظيفية', 'Delete Job Titles', 'core', false, 220),
    -- المستخدمين
    ('users', 'view', 'عرض المستخدمين', 'users', 'view', 'عرض المستخدمين', 'View Users', 'system', false, 230),
    ('users', 'create', 'إضافة المستخدمين', 'users', 'create', 'إضافة المستخدمين', 'Create Users', 'system', false, 240),
    ('users', 'update', 'تعديل المستخدمين', 'users', 'update', 'تعديل المستخدمين', 'Update Users', 'system', false, 250),
    ('users', 'delete', 'حذف المستخدمين', 'users', 'delete', 'حذف المستخدمين', 'Delete Users', 'system', true, 260),
    ('users', 'export', 'تصدير المستخدمين', 'users', 'export', 'تصدير المستخدمين', 'Export Users', 'system', false, 270),
    ('users', 'reset_password', 'إعادة تعيين كلمة مرور مستخدم', 'users', 'manage', 'إعادة تعيين كلمة مرور مستخدم', 'Reset User Password', 'system', true, 280),
    ('users', 'activate', 'تفعيل وتعطيل المستخدمين', 'users', 'manage', 'تفعيل وتعطيل المستخدمين', 'Activate/Deactivate Users', 'system', true, 290),
    ('users', 'impersonate', 'الدخول بحساب مستخدم آخر', 'users', 'manage', 'الدخول بحساب مستخدم آخر', 'Impersonate User', 'system', true, 300),
    -- الأدوار
    ('roles', 'view', 'عرض الأدوار', 'roles', 'view', 'عرض الأدوار', 'View Roles', 'system', false, 310),
    ('roles', 'create', 'إضافة الأدوار', 'roles', 'create', 'إضافة الأدوار', 'Create Roles', 'system', false, 320),
    ('roles', 'update', 'تعديل الأدوار', 'roles', 'update', 'تعديل الأدوار', 'Update Roles', 'system', false, 330),
    ('roles', 'delete', 'حذف الأدوار', 'roles', 'delete', 'حذف الأدوار', 'Delete Roles', 'system', true, 340),
    ('roles', 'assign', 'إسناد الأدوار للمستخدمين', 'roles', 'assign', 'إسناد الأدوار للمستخدمين', 'Assign Roles to Users', 'system', true, 350),
    -- الصلاحيات
    ('permissions', 'view', 'عرض الصلاحيات', 'permissions', 'view', 'عرض الصلاحيات', 'View Permissions', 'system', false, 360),
    ('permissions', 'manage', 'إدارة صلاحيات الأدوار والمستخدمين', 'permissions', 'manage', 'إدارة صلاحيات الأدوار والمستخدمين', 'Manage Role & User Permissions', 'system', true, 370),
    -- الإعدادات
    ('settings', 'view', 'عرض الإعدادات', 'settings', 'view', 'عرض الإعدادات', 'View Settings', 'system', false, 380),
    ('settings', 'update', 'تعديل الإعدادات', 'settings', 'update', 'تعديل الإعدادات', 'Update Settings', 'system', false, 390),
    -- سجل التدقيق
    ('audit_logs', 'view', 'عرض سجل التدقيق', 'audit_logs', 'view', 'عرض سجل التدقيق', 'View Audit Logs', 'system', false, 400),
    ('audit_logs', 'export', 'تصدير سجل التدقيق', 'audit_logs', 'export', 'تصدير سجل التدقيق', 'Export Audit Logs', 'system', false, 410),
    -- مفاتيح الربط
    ('api_keys', 'view', 'عرض مفاتيح الربط', 'api_keys', 'view', 'عرض مفاتيح الربط', 'View API Keys', 'system', false, 420),
    ('api_keys', 'create', 'إضافة مفاتيح الربط', 'api_keys', 'create', 'إضافة مفاتيح الربط', 'Create API Keys', 'system', false, 430),
    ('api_keys', 'update', 'تعديل مفاتيح الربط', 'api_keys', 'update', 'تعديل مفاتيح الربط', 'Update API Keys', 'system', false, 440),
    ('api_keys', 'delete', 'حذف مفاتيح الربط', 'api_keys', 'delete', 'حذف مفاتيح الربط', 'Delete API Keys', 'system', false, 450),
    -- روابط الإشعار الخارجي
    ('webhooks', 'view', 'عرض روابط الإشعار الخارجي', 'webhooks', 'view', 'عرض روابط الإشعار الخارجي', 'View Webhooks', 'system', false, 460),
    ('webhooks', 'create', 'إضافة روابط الإشعار الخارجي', 'webhooks', 'create', 'إضافة روابط الإشعار الخارجي', 'Create Webhooks', 'system', false, 470),
    ('webhooks', 'update', 'تعديل روابط الإشعار الخارجي', 'webhooks', 'update', 'تعديل روابط الإشعار الخارجي', 'Update Webhooks', 'system', false, 480),
    ('webhooks', 'delete', 'حذف روابط الإشعار الخارجي', 'webhooks', 'delete', 'حذف روابط الإشعار الخارجي', 'Delete Webhooks', 'system', false, 490),
    -- الاشتراك
    ('subscription', 'view', 'عرض الاشتراك', 'subscription', 'view', 'عرض الاشتراك', 'View Subscription', 'system', false, 500),
    ('subscription', 'manage', 'إدارة الاشتراك والفوترة', 'subscription', 'manage', 'إدارة الاشتراك والفوترة', 'Manage Subscription & Billing', 'system', true, 510),
    -- الموظفين
    ('employees', 'view', 'عرض الموظفين', 'employees', 'view', 'عرض الموظفين', 'View Employees', 'hr', false, 520),
    ('employees', 'create', 'إضافة الموظفين', 'employees', 'create', 'إضافة الموظفين', 'Create Employees', 'hr', false, 530),
    ('employees', 'update', 'تعديل الموظفين', 'employees', 'update', 'تعديل الموظفين', 'Update Employees', 'hr', false, 540),
    ('employees', 'delete', 'حذف الموظفين', 'employees', 'delete', 'حذف الموظفين', 'Delete Employees', 'hr', true, 550),
    ('employees', 'export', 'تصدير الموظفين', 'employees', 'export', 'تصدير الموظفين', 'Export Employees', 'hr', false, 560),
    ('employees', 'import', 'استيراد الموظفين', 'employees', 'import', 'استيراد الموظفين', 'Import Employees', 'hr', false, 570),
    ('employees', 'view_salary', 'عرض رواتب الموظفين', 'employees', 'view', 'عرض رواتب الموظفين', 'View Employee Salaries', 'hr', true, 580),
    ('employees', 'view_documents', 'عرض مستندات الموظفين', 'employees', 'view', 'عرض مستندات الموظفين', 'View Employee Documents', 'hr', true, 590),
    ('employees', 'manage_documents', 'إدارة مستندات الموظفين', 'employees', 'manage', 'إدارة مستندات الموظفين', 'Manage Employee Documents', 'hr', false, 600),
    -- الحضور
    ('attendance', 'view', 'عرض الحضور', 'attendance', 'view', 'عرض الحضور', 'View Attendance', 'hr', false, 610),
    ('attendance', 'create', 'إضافة الحضور', 'attendance', 'create', 'إضافة الحضور', 'Create Attendance', 'hr', false, 620),
    ('attendance', 'update', 'تعديل الحضور', 'attendance', 'update', 'تعديل الحضور', 'Update Attendance', 'hr', false, 630),
    ('attendance', 'delete', 'حذف الحضور', 'attendance', 'delete', 'حذف الحضور', 'Delete Attendance', 'hr', false, 640),
    ('attendance', 'export', 'تصدير الحضور', 'attendance', 'export', 'تصدير الحضور', 'Export Attendance', 'hr', false, 650),
    ('attendance', 'approve', 'اعتماد الحضور', 'attendance', 'approve', 'اعتماد الحضور', 'Approve Attendance', 'hr', false, 660),
    ('attendance', 'view_all', 'عرض حضور جميع الموظفين', 'attendance', 'view', 'عرض حضور جميع الموظفين', 'View All Attendance', 'hr', false, 670),
    ('attendance', 'correct', 'معالجة طلبات تصحيح الحضور', 'attendance', 'update', 'معالجة طلبات تصحيح الحضور', 'Process Attendance Corrections', 'hr', false, 680),
    ('attendance', 'manage_locations', 'إدارة مواقع البصمة', 'attendance', 'manage', 'إدارة مواقع البصمة', 'Manage Attendance Locations', 'hr', false, 690),
    -- الورديات
    ('shifts', 'view', 'عرض الورديات', 'shifts', 'view', 'عرض الورديات', 'View Shifts', 'hr', false, 700),
    ('shifts', 'create', 'إضافة الورديات', 'shifts', 'create', 'إضافة الورديات', 'Create Shifts', 'hr', false, 710),
    ('shifts', 'update', 'تعديل الورديات', 'shifts', 'update', 'تعديل الورديات', 'Update Shifts', 'hr', false, 720),
    ('shifts', 'delete', 'حذف الورديات', 'shifts', 'delete', 'حذف الورديات', 'Delete Shifts', 'hr', false, 730),
    ('shifts', 'assign', 'إسناد الورديات للموظفين', 'shifts', 'assign', 'إسناد الورديات للموظفين', 'Assign Shifts', 'hr', false, 740),
    -- أنواع الإجازات
    ('leave_types', 'view', 'عرض أنواع الإجازات', 'leave_types', 'view', 'عرض أنواع الإجازات', 'View Leave Types', 'hr', false, 750),
    ('leave_types', 'create', 'إضافة أنواع الإجازات', 'leave_types', 'create', 'إضافة أنواع الإجازات', 'Create Leave Types', 'hr', false, 760),
    ('leave_types', 'update', 'تعديل أنواع الإجازات', 'leave_types', 'update', 'تعديل أنواع الإجازات', 'Update Leave Types', 'hr', false, 770),
    ('leave_types', 'delete', 'حذف أنواع الإجازات', 'leave_types', 'delete', 'حذف أنواع الإجازات', 'Delete Leave Types', 'hr', false, 780),
    -- طلبات الإجازات
    ('leave_requests', 'view', 'عرض طلبات الإجازات', 'leave_requests', 'view', 'عرض طلبات الإجازات', 'View Leave Requests', 'hr', false, 790),
    ('leave_requests', 'create', 'إضافة طلبات الإجازات', 'leave_requests', 'create', 'إضافة طلبات الإجازات', 'Create Leave Requests', 'hr', false, 800),
    ('leave_requests', 'update', 'تعديل طلبات الإجازات', 'leave_requests', 'update', 'تعديل طلبات الإجازات', 'Update Leave Requests', 'hr', false, 810),
    ('leave_requests', 'delete', 'حذف طلبات الإجازات', 'leave_requests', 'delete', 'حذف طلبات الإجازات', 'Delete Leave Requests', 'hr', false, 820),
    ('leave_requests', 'export', 'تصدير طلبات الإجازات', 'leave_requests', 'export', 'تصدير طلبات الإجازات', 'Export Leave Requests', 'hr', false, 830),
    ('leave_requests', 'approve', 'اعتماد طلبات الإجازات', 'leave_requests', 'approve', 'اعتماد طلبات الإجازات', 'Approve Leave Requests', 'hr', false, 840),
    ('leave_requests', 'reject', 'رفض طلبات الإجازات', 'leave_requests', 'approve', 'رفض طلبات الإجازات', 'Reject Leave Requests', 'hr', false, 850),
    ('leave_requests', 'cancel', 'إلغاء طلبات الإجازات', 'leave_requests', 'update', 'إلغاء طلبات الإجازات', 'Cancel Leave Requests', 'hr', false, 860),
    -- أرصدة الإجازات
    ('leave_balances', 'view', 'عرض أرصدة الإجازات', 'leave_balances', 'view', 'عرض أرصدة الإجازات', 'View Leave Balances', 'hr', false, 870),
    ('leave_balances', 'update', 'تعديل أرصدة الإجازات', 'leave_balances', 'update', 'تعديل أرصدة الإجازات', 'Update Leave Balances', 'hr', false, 880),
    ('leave_balances', 'export', 'تصدير أرصدة الإجازات', 'leave_balances', 'export', 'تصدير أرصدة الإجازات', 'Export Leave Balances', 'hr', false, 890),
    -- الاستئذانات
    ('hourly_leaves', 'view', 'عرض الاستئذانات', 'hourly_leaves', 'view', 'عرض الاستئذانات', 'View Hourly Leaves', 'hr', false, 900),
    ('hourly_leaves', 'create', 'إضافة الاستئذانات', 'hourly_leaves', 'create', 'إضافة الاستئذانات', 'Create Hourly Leaves', 'hr', false, 910),
    ('hourly_leaves', 'update', 'تعديل الاستئذانات', 'hourly_leaves', 'update', 'تعديل الاستئذانات', 'Update Hourly Leaves', 'hr', false, 920),
    ('hourly_leaves', 'delete', 'حذف الاستئذانات', 'hourly_leaves', 'delete', 'حذف الاستئذانات', 'Delete Hourly Leaves', 'hr', false, 930),
    ('hourly_leaves', 'export', 'تصدير الاستئذانات', 'hourly_leaves', 'export', 'تصدير الاستئذانات', 'Export Hourly Leaves', 'hr', false, 940),
    ('hourly_leaves', 'approve', 'اعتماد الاستئذانات', 'hourly_leaves', 'approve', 'اعتماد الاستئذانات', 'Approve Hourly Leaves', 'hr', false, 950),
    ('hourly_leaves', 'reject', 'رفض الاستئذانات', 'hourly_leaves', 'approve', 'رفض الاستئذانات', 'Reject Hourly Leaves', 'hr', false, 960),
    -- العطل الرسمية
    ('holidays', 'view', 'عرض العطل الرسمية', 'holidays', 'view', 'عرض العطل الرسمية', 'View Holidays', 'hr', false, 970),
    ('holidays', 'create', 'إضافة العطل الرسمية', 'holidays', 'create', 'إضافة العطل الرسمية', 'Create Holidays', 'hr', false, 980),
    ('holidays', 'update', 'تعديل العطل الرسمية', 'holidays', 'update', 'تعديل العطل الرسمية', 'Update Holidays', 'hr', false, 990),
    ('holidays', 'delete', 'حذف العطل الرسمية', 'holidays', 'delete', 'حذف العطل الرسمية', 'Delete Holidays', 'hr', false, 1000),
    -- الغيابات
    ('absences', 'view', 'عرض الغيابات', 'absences', 'view', 'عرض الغيابات', 'View Absences', 'hr', false, 1010),
    ('absences', 'create', 'إضافة الغيابات', 'absences', 'create', 'إضافة الغيابات', 'Create Absences', 'hr', false, 1020),
    ('absences', 'update', 'تعديل الغيابات', 'absences', 'update', 'تعديل الغيابات', 'Update Absences', 'hr', false, 1030),
    ('absences', 'delete', 'حذف الغيابات', 'absences', 'delete', 'حذف الغيابات', 'Delete Absences', 'hr', false, 1040),
    ('absences', 'export', 'تصدير الغيابات', 'absences', 'export', 'تصدير الغيابات', 'Export Absences', 'hr', false, 1050),
    ('absences', 'approve', 'اعتماد الغيابات', 'absences', 'approve', 'اعتماد الغيابات', 'Approve Absences', 'hr', false, 1060),
    -- العمل الإضافي
    ('overtime', 'view', 'عرض العمل الإضافي', 'overtime', 'view', 'عرض العمل الإضافي', 'View Overtime', 'hr', false, 1070),
    ('overtime', 'create', 'إضافة العمل الإضافي', 'overtime', 'create', 'إضافة العمل الإضافي', 'Create Overtime', 'hr', false, 1080),
    ('overtime', 'update', 'تعديل العمل الإضافي', 'overtime', 'update', 'تعديل العمل الإضافي', 'Update Overtime', 'hr', false, 1090),
    ('overtime', 'delete', 'حذف العمل الإضافي', 'overtime', 'delete', 'حذف العمل الإضافي', 'Delete Overtime', 'hr', false, 1100),
    ('overtime', 'export', 'تصدير العمل الإضافي', 'overtime', 'export', 'تصدير العمل الإضافي', 'Export Overtime', 'hr', false, 1110),
    ('overtime', 'approve', 'اعتماد العمل الإضافي', 'overtime', 'approve', 'اعتماد العمل الإضافي', 'Approve Overtime', 'hr', false, 1120),
    ('overtime', 'reject', 'رفض العمل الإضافي', 'overtime', 'approve', 'رفض العمل الإضافي', 'Reject Overtime', 'hr', false, 1130),
    -- العقود
    ('contracts', 'view', 'عرض العقود', 'contracts', 'view', 'عرض العقود', 'View Contracts', 'hr', false, 1140),
    ('contracts', 'create', 'إضافة العقود', 'contracts', 'create', 'إضافة العقود', 'Create Contracts', 'hr', false, 1150),
    ('contracts', 'update', 'تعديل العقود', 'contracts', 'update', 'تعديل العقود', 'Update Contracts', 'hr', false, 1160),
    ('contracts', 'delete', 'حذف العقود', 'contracts', 'delete', 'حذف العقود', 'Delete Contracts', 'hr', false, 1170),
    ('contracts', 'export', 'تصدير العقود', 'contracts', 'export', 'تصدير العقود', 'Export Contracts', 'hr', false, 1180),
    ('contracts', 'approve', 'اعتماد العقود', 'contracts', 'approve', 'اعتماد العقود', 'Approve Contracts', 'hr', false, 1190),
    ('contracts', 'print', 'طباعة العقود', 'contracts', 'print', 'طباعة العقود', 'Print Contracts', 'hr', false, 1200),
    ('contracts', 'renew', 'تجديد العقود', 'contracts', 'update', 'تجديد العقود', 'Renew Contracts', 'hr', false, 1210),
    ('contracts', 'terminate', 'إنهاء العقود', 'contracts', 'update', 'إنهاء العقود', 'Terminate Contracts', 'hr', true, 1220),
    -- الترقيات
    ('promotions', 'view', 'عرض الترقيات', 'promotions', 'view', 'عرض الترقيات', 'View Promotions', 'hr', false, 1230),
    ('promotions', 'create', 'إضافة الترقيات', 'promotions', 'create', 'إضافة الترقيات', 'Create Promotions', 'hr', false, 1240),
    ('promotions', 'update', 'تعديل الترقيات', 'promotions', 'update', 'تعديل الترقيات', 'Update Promotions', 'hr', false, 1250),
    ('promotions', 'delete', 'حذف الترقيات', 'promotions', 'delete', 'حذف الترقيات', 'Delete Promotions', 'hr', false, 1260),
    ('promotions', 'export', 'تصدير الترقيات', 'promotions', 'export', 'تصدير الترقيات', 'Export Promotions', 'hr', false, 1270),
    ('promotions', 'approve', 'اعتماد الترقيات', 'promotions', 'approve', 'اعتماد الترقيات', 'Approve Promotions', 'hr', false, 1280),
    ('promotions', 'reject', 'رفض الترقيات', 'promotions', 'approve', 'رفض الترقيات', 'Reject Promotions', 'hr', false, 1290),
    -- الاستقالات
    ('resignations', 'view', 'عرض الاستقالات', 'resignations', 'view', 'عرض الاستقالات', 'View Resignations', 'hr', false, 1300),
    ('resignations', 'create', 'إضافة الاستقالات', 'resignations', 'create', 'إضافة الاستقالات', 'Create Resignations', 'hr', false, 1310),
    ('resignations', 'update', 'تعديل الاستقالات', 'resignations', 'update', 'تعديل الاستقالات', 'Update Resignations', 'hr', false, 1320),
    ('resignations', 'delete', 'حذف الاستقالات', 'resignations', 'delete', 'حذف الاستقالات', 'Delete Resignations', 'hr', false, 1330),
    ('resignations', 'export', 'تصدير الاستقالات', 'resignations', 'export', 'تصدير الاستقالات', 'Export Resignations', 'hr', false, 1340),
    ('resignations', 'approve', 'اعتماد الاستقالات', 'resignations', 'approve', 'اعتماد الاستقالات', 'Approve Resignations', 'hr', false, 1350),
    ('resignations', 'reject', 'رفض الاستقالات', 'resignations', 'approve', 'رفض الاستقالات', 'Reject Resignations', 'hr', false, 1360),
    -- إنهاء الخدمات
    ('terminations', 'view', 'عرض إنهاء الخدمات', 'terminations', 'view', 'عرض إنهاء الخدمات', 'View Terminations', 'hr', false, 1370),
    ('terminations', 'create', 'إضافة إنهاء الخدمات', 'terminations', 'create', 'إضافة إنهاء الخدمات', 'Create Terminations', 'hr', false, 1380),
    ('terminations', 'update', 'تعديل إنهاء الخدمات', 'terminations', 'update', 'تعديل إنهاء الخدمات', 'Update Terminations', 'hr', false, 1390),
    ('terminations', 'delete', 'حذف إنهاء الخدمات', 'terminations', 'delete', 'حذف إنهاء الخدمات', 'Delete Terminations', 'hr', false, 1400),
    ('terminations', 'export', 'تصدير إنهاء الخدمات', 'terminations', 'export', 'تصدير إنهاء الخدمات', 'Export Terminations', 'hr', false, 1410),
    ('terminations', 'approve', 'اعتماد إنهاء الخدمات', 'terminations', 'approve', 'اعتماد إنهاء الخدمات', 'Approve Terminations', 'hr', false, 1420),
    -- مستحقات نهاية الخدمة
    ('end_of_service', 'view', 'عرض مستحقات نهاية الخدمة', 'end_of_service', 'view', 'عرض مستحقات نهاية الخدمة', 'View End of Service', 'hr', false, 1430),
    ('end_of_service', 'create', 'إضافة مستحقات نهاية الخدمة', 'end_of_service', 'create', 'إضافة مستحقات نهاية الخدمة', 'Create End of Service', 'hr', false, 1440),
    ('end_of_service', 'update', 'تعديل مستحقات نهاية الخدمة', 'end_of_service', 'update', 'تعديل مستحقات نهاية الخدمة', 'Update End of Service', 'hr', false, 1450),
    ('end_of_service', 'delete', 'حذف مستحقات نهاية الخدمة', 'end_of_service', 'delete', 'حذف مستحقات نهاية الخدمة', 'Delete End of Service', 'hr', false, 1460),
    ('end_of_service', 'export', 'تصدير مستحقات نهاية الخدمة', 'end_of_service', 'export', 'تصدير مستحقات نهاية الخدمة', 'Export End of Service', 'hr', false, 1470),
    ('end_of_service', 'approve', 'اعتماد مستحقات نهاية الخدمة', 'end_of_service', 'approve', 'اعتماد مستحقات نهاية الخدمة', 'Approve End of Service', 'hr', false, 1480),
    -- العهد
    ('employee_assets', 'view', 'عرض العهد', 'employee_assets', 'view', 'عرض العهد', 'View Employee Assets', 'hr', false, 1490),
    ('employee_assets', 'create', 'إضافة العهد', 'employee_assets', 'create', 'إضافة العهد', 'Create Employee Assets', 'hr', false, 1500),
    ('employee_assets', 'update', 'تعديل العهد', 'employee_assets', 'update', 'تعديل العهد', 'Update Employee Assets', 'hr', false, 1510),
    ('employee_assets', 'delete', 'حذف العهد', 'employee_assets', 'delete', 'حذف العهد', 'Delete Employee Assets', 'hr', false, 1520),
    ('employee_assets', 'export', 'تصدير العهد', 'employee_assets', 'export', 'تصدير العهد', 'Export Employee Assets', 'hr', false, 1530),
    -- الإنذارات والجزاءات
    ('disciplinary', 'view', 'عرض الإنذارات والجزاءات', 'disciplinary', 'view', 'عرض الإنذارات والجزاءات', 'View Disciplinary Actions', 'hr', false, 1540),
    ('disciplinary', 'create', 'إضافة الإنذارات والجزاءات', 'disciplinary', 'create', 'إضافة الإنذارات والجزاءات', 'Create Disciplinary Actions', 'hr', false, 1550),
    ('disciplinary', 'update', 'تعديل الإنذارات والجزاءات', 'disciplinary', 'update', 'تعديل الإنذارات والجزاءات', 'Update Disciplinary Actions', 'hr', false, 1560),
    ('disciplinary', 'delete', 'حذف الإنذارات والجزاءات', 'disciplinary', 'delete', 'حذف الإنذارات والجزاءات', 'Delete Disciplinary Actions', 'hr', false, 1570),
    ('disciplinary', 'export', 'تصدير الإنذارات والجزاءات', 'disciplinary', 'export', 'تصدير الإنذارات والجزاءات', 'Export Disciplinary Actions', 'hr', false, 1580),
    -- تقييم الأداء
    ('performance', 'view', 'عرض تقييم الأداء', 'performance', 'view', 'عرض تقييم الأداء', 'View Performance Reviews', 'hr', false, 1590),
    ('performance', 'create', 'إضافة تقييم الأداء', 'performance', 'create', 'إضافة تقييم الأداء', 'Create Performance Reviews', 'hr', false, 1600),
    ('performance', 'update', 'تعديل تقييم الأداء', 'performance', 'update', 'تعديل تقييم الأداء', 'Update Performance Reviews', 'hr', false, 1610),
    ('performance', 'delete', 'حذف تقييم الأداء', 'performance', 'delete', 'حذف تقييم الأداء', 'Delete Performance Reviews', 'hr', false, 1620),
    ('performance', 'export', 'تصدير تقييم الأداء', 'performance', 'export', 'تصدير تقييم الأداء', 'Export Performance Reviews', 'hr', false, 1630),
    ('performance', 'approve', 'اعتماد تقييم الأداء', 'performance', 'approve', 'اعتماد تقييم الأداء', 'Approve Performance Reviews', 'hr', false, 1640),
    -- التدريب
    ('training', 'view', 'عرض التدريب', 'training', 'view', 'عرض التدريب', 'View Training', 'hr', false, 1650),
    ('training', 'create', 'إضافة التدريب', 'training', 'create', 'إضافة التدريب', 'Create Training', 'hr', false, 1660),
    ('training', 'update', 'تعديل التدريب', 'training', 'update', 'تعديل التدريب', 'Update Training', 'hr', false, 1670),
    ('training', 'delete', 'حذف التدريب', 'training', 'delete', 'حذف التدريب', 'Delete Training', 'hr', false, 1680),
    ('training', 'export', 'تصدير التدريب', 'training', 'export', 'تصدير التدريب', 'Export Training', 'hr', false, 1690),
    -- المهام
    ('tasks', 'view', 'عرض المهام', 'tasks', 'view', 'عرض المهام', 'View Tasks', 'hr', false, 1700),
    ('tasks', 'create', 'إضافة المهام', 'tasks', 'create', 'إضافة المهام', 'Create Tasks', 'hr', false, 1710),
    ('tasks', 'update', 'تعديل المهام', 'tasks', 'update', 'تعديل المهام', 'Update Tasks', 'hr', false, 1720),
    ('tasks', 'delete', 'حذف المهام', 'tasks', 'delete', 'حذف المهام', 'Delete Tasks', 'hr', false, 1730),
    ('tasks', 'assign', 'إسناد المهام', 'tasks', 'assign', 'إسناد المهام', 'Assign Tasks', 'hr', false, 1740),
    -- التعاميم
    ('announcements', 'view', 'عرض التعاميم', 'announcements', 'view', 'عرض التعاميم', 'View Announcements', 'hr', false, 1750),
    ('announcements', 'create', 'إضافة التعاميم', 'announcements', 'create', 'إضافة التعاميم', 'Create Announcements', 'hr', false, 1760),
    ('announcements', 'update', 'تعديل التعاميم', 'announcements', 'update', 'تعديل التعاميم', 'Update Announcements', 'hr', false, 1770),
    ('announcements', 'delete', 'حذف التعاميم', 'announcements', 'delete', 'حذف التعاميم', 'Delete Announcements', 'hr', false, 1780),
    ('announcements', 'publish', 'نشر التعاميم', 'announcements', 'manage', 'نشر التعاميم', 'Publish Announcements', 'hr', false, 1790),
    -- مسارات الاعتماد
    ('approval_workflows', 'view', 'عرض مسارات الاعتماد', 'approval_workflows', 'view', 'عرض مسارات الاعتماد', 'View Approval Workflows', 'hr', false, 1800),
    ('approval_workflows', 'create', 'إضافة مسارات الاعتماد', 'approval_workflows', 'create', 'إضافة مسارات الاعتماد', 'Create Approval Workflows', 'hr', false, 1810),
    ('approval_workflows', 'update', 'تعديل مسارات الاعتماد', 'approval_workflows', 'update', 'تعديل مسارات الاعتماد', 'Update Approval Workflows', 'hr', false, 1820),
    ('approval_workflows', 'delete', 'حذف مسارات الاعتماد', 'approval_workflows', 'delete', 'حذف مسارات الاعتماد', 'Delete Approval Workflows', 'hr', false, 1830),
    -- مسيرات الرواتب
    ('payroll', 'view', 'عرض مسيرات الرواتب', 'payroll', 'view', 'عرض مسيرات الرواتب', 'View Payroll Runs', 'payroll', false, 1840),
    ('payroll', 'create', 'إضافة مسيرات الرواتب', 'payroll', 'create', 'إضافة مسيرات الرواتب', 'Create Payroll Runs', 'payroll', false, 1850),
    ('payroll', 'update', 'تعديل مسيرات الرواتب', 'payroll', 'update', 'تعديل مسيرات الرواتب', 'Update Payroll Runs', 'payroll', false, 1860),
    ('payroll', 'delete', 'حذف مسيرات الرواتب', 'payroll', 'delete', 'حذف مسيرات الرواتب', 'Delete Payroll Runs', 'payroll', true, 1870),
    ('payroll', 'export', 'تصدير مسيرات الرواتب', 'payroll', 'export', 'تصدير مسيرات الرواتب', 'Export Payroll Runs', 'payroll', false, 1880),
    ('payroll', 'approve', 'اعتماد مسيرات الرواتب', 'payroll', 'approve', 'اعتماد مسيرات الرواتب', 'Approve Payroll Runs', 'payroll', true, 1890),
    ('payroll', 'print', 'طباعة مسيرات الرواتب', 'payroll', 'print', 'طباعة مسيرات الرواتب', 'Print Payroll Runs', 'payroll', false, 1900),
    ('payroll', 'process', 'تشغيل واحتساب الرواتب', 'payroll', 'manage', 'تشغيل واحتساب الرواتب', 'Process Payroll', 'payroll', true, 1910),
    ('payroll', 'pay', 'صرف الرواتب', 'payroll', 'manage', 'صرف الرواتب', 'Pay Salaries', 'payroll', true, 1920),
    -- قسائم الرواتب
    ('salary_payments', 'view', 'عرض قسائم الرواتب', 'salary_payments', 'view', 'عرض قسائم الرواتب', 'View Payslips', 'payroll', false, 1930),
    ('salary_payments', 'create', 'إضافة قسائم الرواتب', 'salary_payments', 'create', 'إضافة قسائم الرواتب', 'Create Payslips', 'payroll', false, 1940),
    ('salary_payments', 'update', 'تعديل قسائم الرواتب', 'salary_payments', 'update', 'تعديل قسائم الرواتب', 'Update Payslips', 'payroll', false, 1950),
    ('salary_payments', 'delete', 'حذف قسائم الرواتب', 'salary_payments', 'delete', 'حذف قسائم الرواتب', 'Delete Payslips', 'payroll', false, 1960),
    ('salary_payments', 'export', 'تصدير قسائم الرواتب', 'salary_payments', 'export', 'تصدير قسائم الرواتب', 'Export Payslips', 'payroll', false, 1970),
    ('salary_payments', 'print', 'طباعة قسائم الرواتب', 'salary_payments', 'print', 'طباعة قسائم الرواتب', 'Print Payslips', 'payroll', false, 1980),
    -- البدلات ومكونات الراتب
    ('salary_components', 'view', 'عرض البدلات ومكونات الراتب', 'salary_components', 'view', 'عرض البدلات ومكونات الراتب', 'View Salary Components', 'payroll', false, 1990),
    ('salary_components', 'create', 'إضافة البدلات ومكونات الراتب', 'salary_components', 'create', 'إضافة البدلات ومكونات الراتب', 'Create Salary Components', 'payroll', false, 2000),
    ('salary_components', 'update', 'تعديل البدلات ومكونات الراتب', 'salary_components', 'update', 'تعديل البدلات ومكونات الراتب', 'Update Salary Components', 'payroll', false, 2010),
    ('salary_components', 'delete', 'حذف البدلات ومكونات الراتب', 'salary_components', 'delete', 'حذف البدلات ومكونات الراتب', 'Delete Salary Components', 'payroll', false, 2020),
    -- السلف
    ('advances', 'view', 'عرض السلف', 'advances', 'view', 'عرض السلف', 'View Advances', 'payroll', false, 2030),
    ('advances', 'create', 'إضافة السلف', 'advances', 'create', 'إضافة السلف', 'Create Advances', 'payroll', false, 2040),
    ('advances', 'update', 'تعديل السلف', 'advances', 'update', 'تعديل السلف', 'Update Advances', 'payroll', false, 2050),
    ('advances', 'delete', 'حذف السلف', 'advances', 'delete', 'حذف السلف', 'Delete Advances', 'payroll', false, 2060),
    ('advances', 'export', 'تصدير السلف', 'advances', 'export', 'تصدير السلف', 'Export Advances', 'payroll', false, 2070),
    ('advances', 'approve', 'اعتماد السلف', 'advances', 'approve', 'اعتماد السلف', 'Approve Advances', 'payroll', false, 2080),
    ('advances', 'reject', 'رفض السلف', 'advances', 'approve', 'رفض السلف', 'Reject Advances', 'payroll', false, 2090),
    -- المكافآت
    ('rewards', 'view', 'عرض المكافآت', 'rewards', 'view', 'عرض المكافآت', 'View Rewards', 'payroll', false, 2100),
    ('rewards', 'create', 'إضافة المكافآت', 'rewards', 'create', 'إضافة المكافآت', 'Create Rewards', 'payroll', false, 2110),
    ('rewards', 'update', 'تعديل المكافآت', 'rewards', 'update', 'تعديل المكافآت', 'Update Rewards', 'payroll', false, 2120),
    ('rewards', 'delete', 'حذف المكافآت', 'rewards', 'delete', 'حذف المكافآت', 'Delete Rewards', 'payroll', false, 2130),
    ('rewards', 'export', 'تصدير المكافآت', 'rewards', 'export', 'تصدير المكافآت', 'Export Rewards', 'payroll', false, 2140),
    ('rewards', 'approve', 'اعتماد المكافآت', 'rewards', 'approve', 'اعتماد المكافآت', 'Approve Rewards', 'payroll', false, 2150),
    -- الخصومات
    ('deductions', 'view', 'عرض الخصومات', 'deductions', 'view', 'عرض الخصومات', 'View Deductions', 'payroll', false, 2160),
    ('deductions', 'create', 'إضافة الخصومات', 'deductions', 'create', 'إضافة الخصومات', 'Create Deductions', 'payroll', false, 2170),
    ('deductions', 'update', 'تعديل الخصومات', 'deductions', 'update', 'تعديل الخصومات', 'Update Deductions', 'payroll', false, 2180),
    ('deductions', 'delete', 'حذف الخصومات', 'deductions', 'delete', 'حذف الخصومات', 'Delete Deductions', 'payroll', false, 2190),
    ('deductions', 'export', 'تصدير الخصومات', 'deductions', 'export', 'تصدير الخصومات', 'Export Deductions', 'payroll', false, 2200),
    ('deductions', 'approve', 'اعتماد الخصومات', 'deductions', 'approve', 'اعتماد الخصومات', 'Approve Deductions', 'payroll', false, 2210),
    -- المصروفات
    ('expenses', 'view', 'عرض المصروفات', 'expenses', 'view', 'عرض المصروفات', 'View Expenses', 'payroll', false, 2220),
    ('expenses', 'create', 'إضافة المصروفات', 'expenses', 'create', 'إضافة المصروفات', 'Create Expenses', 'payroll', false, 2230),
    ('expenses', 'update', 'تعديل المصروفات', 'expenses', 'update', 'تعديل المصروفات', 'Update Expenses', 'payroll', false, 2240),
    ('expenses', 'delete', 'حذف المصروفات', 'expenses', 'delete', 'حذف المصروفات', 'Delete Expenses', 'payroll', false, 2250),
    ('expenses', 'export', 'تصدير المصروفات', 'expenses', 'export', 'تصدير المصروفات', 'Export Expenses', 'payroll', false, 2260),
    ('expenses', 'approve', 'اعتماد المصروفات', 'expenses', 'approve', 'اعتماد المصروفات', 'Approve Expenses', 'payroll', false, 2270),
    ('expenses', 'reject', 'رفض المصروفات', 'expenses', 'approve', 'رفض المصروفات', 'Reject Expenses', 'payroll', false, 2280),
    -- الوظائف الشاغرة
    ('job_postings', 'view', 'عرض الوظائف الشاغرة', 'job_postings', 'view', 'عرض الوظائف الشاغرة', 'View Job Postings', 'recruitment', false, 2290),
    ('job_postings', 'create', 'إضافة الوظائف الشاغرة', 'job_postings', 'create', 'إضافة الوظائف الشاغرة', 'Create Job Postings', 'recruitment', false, 2300),
    ('job_postings', 'update', 'تعديل الوظائف الشاغرة', 'job_postings', 'update', 'تعديل الوظائف الشاغرة', 'Update Job Postings', 'recruitment', false, 2310),
    ('job_postings', 'delete', 'حذف الوظائف الشاغرة', 'job_postings', 'delete', 'حذف الوظائف الشاغرة', 'Delete Job Postings', 'recruitment', false, 2320),
    ('job_postings', 'export', 'تصدير الوظائف الشاغرة', 'job_postings', 'export', 'تصدير الوظائف الشاغرة', 'Export Job Postings', 'recruitment', false, 2330),
    ('job_postings', 'publish', 'نشر الوظائف', 'job_postings', 'manage', 'نشر الوظائف', 'Publish Job Postings', 'recruitment', false, 2340),
    -- المرشحين
    ('candidates', 'view', 'عرض المرشحين', 'candidates', 'view', 'عرض المرشحين', 'View Candidates', 'recruitment', false, 2350),
    ('candidates', 'create', 'إضافة المرشحين', 'candidates', 'create', 'إضافة المرشحين', 'Create Candidates', 'recruitment', false, 2360),
    ('candidates', 'update', 'تعديل المرشحين', 'candidates', 'update', 'تعديل المرشحين', 'Update Candidates', 'recruitment', false, 2370),
    ('candidates', 'delete', 'حذف المرشحين', 'candidates', 'delete', 'حذف المرشحين', 'Delete Candidates', 'recruitment', false, 2380),
    ('candidates', 'export', 'تصدير المرشحين', 'candidates', 'export', 'تصدير المرشحين', 'Export Candidates', 'recruitment', false, 2390),
    ('candidates', 'import', 'استيراد المرشحين', 'candidates', 'import', 'استيراد المرشحين', 'Import Candidates', 'recruitment', false, 2400),
    -- طلبات التوظيف
    ('job_applications', 'view', 'عرض طلبات التوظيف', 'job_applications', 'view', 'عرض طلبات التوظيف', 'View Job Applications', 'recruitment', false, 2410),
    ('job_applications', 'create', 'إضافة طلبات التوظيف', 'job_applications', 'create', 'إضافة طلبات التوظيف', 'Create Job Applications', 'recruitment', false, 2420),
    ('job_applications', 'update', 'تعديل طلبات التوظيف', 'job_applications', 'update', 'تعديل طلبات التوظيف', 'Update Job Applications', 'recruitment', false, 2430),
    ('job_applications', 'delete', 'حذف طلبات التوظيف', 'job_applications', 'delete', 'حذف طلبات التوظيف', 'Delete Job Applications', 'recruitment', false, 2440),
    ('job_applications', 'export', 'تصدير طلبات التوظيف', 'job_applications', 'export', 'تصدير طلبات التوظيف', 'Export Job Applications', 'recruitment', false, 2450),
    -- المقابلات
    ('interviews', 'view', 'عرض المقابلات', 'interviews', 'view', 'عرض المقابلات', 'View Interviews', 'recruitment', false, 2460),
    ('interviews', 'create', 'إضافة المقابلات', 'interviews', 'create', 'إضافة المقابلات', 'Create Interviews', 'recruitment', false, 2470),
    ('interviews', 'update', 'تعديل المقابلات', 'interviews', 'update', 'تعديل المقابلات', 'Update Interviews', 'recruitment', false, 2480),
    ('interviews', 'delete', 'حذف المقابلات', 'interviews', 'delete', 'حذف المقابلات', 'Delete Interviews', 'recruitment', false, 2490),
    -- عروض العمل
    ('job_offers', 'view', 'عرض عروض العمل', 'job_offers', 'view', 'عرض عروض العمل', 'View Job Offers', 'recruitment', false, 2500),
    ('job_offers', 'create', 'إضافة عروض العمل', 'job_offers', 'create', 'إضافة عروض العمل', 'Create Job Offers', 'recruitment', false, 2510),
    ('job_offers', 'update', 'تعديل عروض العمل', 'job_offers', 'update', 'تعديل عروض العمل', 'Update Job Offers', 'recruitment', false, 2520),
    ('job_offers', 'delete', 'حذف عروض العمل', 'job_offers', 'delete', 'حذف عروض العمل', 'Delete Job Offers', 'recruitment', false, 2530),
    ('job_offers', 'approve', 'اعتماد عروض العمل', 'job_offers', 'approve', 'اعتماد عروض العمل', 'Approve Job Offers', 'recruitment', false, 2540),
    ('job_offers', 'print', 'طباعة عروض العمل', 'job_offers', 'print', 'طباعة عروض العمل', 'Print Job Offers', 'recruitment', false, 2550),
    -- التعيينات
    ('hiring', 'view', 'عرض التعيينات', 'hiring', 'view', 'عرض التعيينات', 'View Hiring', 'recruitment', false, 2560),
    ('hiring', 'create', 'إضافة التعيينات', 'hiring', 'create', 'إضافة التعيينات', 'Create Hiring', 'recruitment', false, 2570),
    ('hiring', 'update', 'تعديل التعيينات', 'hiring', 'update', 'تعديل التعيينات', 'Update Hiring', 'recruitment', false, 2580),
    ('hiring', 'delete', 'حذف التعيينات', 'hiring', 'delete', 'حذف التعيينات', 'Delete Hiring', 'recruitment', false, 2590),
    ('hiring', 'approve', 'اعتماد التعيينات', 'hiring', 'approve', 'اعتماد التعيينات', 'Approve Hiring', 'recruitment', false, 2600),
    -- التجار
    ('merchants', 'view', 'عرض التجار', 'merchants', 'view', 'عرض التجار', 'View Merchants', 'operations', false, 2610),
    ('merchants', 'create', 'إضافة التجار', 'merchants', 'create', 'إضافة التجار', 'Create Merchants', 'operations', false, 2620),
    ('merchants', 'update', 'تعديل التجار', 'merchants', 'update', 'تعديل التجار', 'Update Merchants', 'operations', false, 2630),
    ('merchants', 'delete', 'حذف التجار', 'merchants', 'delete', 'حذف التجار', 'Delete Merchants', 'operations', false, 2640),
    ('merchants', 'export', 'تصدير التجار', 'merchants', 'export', 'تصدير التجار', 'Export Merchants', 'operations', false, 2650),
    ('merchants', 'import', 'استيراد التجار', 'merchants', 'import', 'استيراد التجار', 'Import Merchants', 'operations', false, 2660),
    ('merchants', 'view_balance', 'عرض أرصدة التجار', 'merchants', 'view', 'عرض أرصدة التجار', 'View Merchant Balances', 'operations', true, 2670),
    ('merchants', 'assign_representative', 'ربط التجار بالمندوبين', 'merchants', 'assign', 'ربط التجار بالمندوبين', 'Assign Representatives to Merchants', 'operations', false, 2680),
    -- المندوبين
    ('representatives', 'view', 'عرض المندوبين', 'representatives', 'view', 'عرض المندوبين', 'View Representatives', 'operations', false, 2690),
    ('representatives', 'create', 'إضافة المندوبين', 'representatives', 'create', 'إضافة المندوبين', 'Create Representatives', 'operations', false, 2700),
    ('representatives', 'update', 'تعديل المندوبين', 'representatives', 'update', 'تعديل المندوبين', 'Update Representatives', 'operations', false, 2710),
    ('representatives', 'delete', 'حذف المندوبين', 'representatives', 'delete', 'حذف المندوبين', 'Delete Representatives', 'operations', false, 2720),
    ('representatives', 'export', 'تصدير المندوبين', 'representatives', 'export', 'تصدير المندوبين', 'Export Representatives', 'operations', false, 2730),
    ('representatives', 'import', 'استيراد المندوبين', 'representatives', 'import', 'استيراد المندوبين', 'Import Representatives', 'operations', false, 2740),
    ('representatives', 'track', 'تتبع مواقع المندوبين مباشرة', 'representatives', 'view', 'تتبع مواقع المندوبين مباشرة', 'Live-Track Representatives', 'operations', true, 2750),
    ('representatives', 'view_performance', 'عرض أداء المندوبين', 'representatives', 'view', 'عرض أداء المندوبين', 'View Representative Performance', 'operations', false, 2760),
    -- العملاء
    ('customers', 'view', 'عرض العملاء', 'customers', 'view', 'عرض العملاء', 'View Customers', 'operations', false, 2770),
    ('customers', 'create', 'إضافة العملاء', 'customers', 'create', 'إضافة العملاء', 'Create Customers', 'operations', false, 2780),
    ('customers', 'update', 'تعديل العملاء', 'customers', 'update', 'تعديل العملاء', 'Update Customers', 'operations', false, 2790),
    ('customers', 'delete', 'حذف العملاء', 'customers', 'delete', 'حذف العملاء', 'Delete Customers', 'operations', false, 2800),
    ('customers', 'export', 'تصدير العملاء', 'customers', 'export', 'تصدير العملاء', 'Export Customers', 'operations', false, 2810),
    ('customers', 'blacklist', 'حظر العملاء', 'customers', 'manage', 'حظر العملاء', 'Blacklist Customers', 'operations', false, 2820),
    -- الطلبات
    ('orders', 'view', 'عرض الطلبات', 'orders', 'view', 'عرض الطلبات', 'View Orders', 'operations', false, 2830),
    ('orders', 'create', 'إضافة الطلبات', 'orders', 'create', 'إضافة الطلبات', 'Create Orders', 'operations', false, 2840),
    ('orders', 'update', 'تعديل الطلبات', 'orders', 'update', 'تعديل الطلبات', 'Update Orders', 'operations', false, 2850),
    ('orders', 'delete', 'حذف الطلبات', 'orders', 'delete', 'حذف الطلبات', 'Delete Orders', 'operations', false, 2860),
    ('orders', 'export', 'تصدير الطلبات', 'orders', 'export', 'تصدير الطلبات', 'Export Orders', 'operations', false, 2870),
    ('orders', 'import', 'استيراد الطلبات', 'orders', 'import', 'استيراد الطلبات', 'Import Orders', 'operations', false, 2880),
    ('orders', 'cancel', 'إلغاء الطلبات', 'orders', 'update', 'إلغاء الطلبات', 'Cancel Orders', 'operations', false, 2890),
    -- الشحنات
    ('shipments', 'view', 'عرض الشحنات', 'shipments', 'view', 'عرض الشحنات', 'View Shipments', 'operations', false, 2900),
    ('shipments', 'create', 'إضافة الشحنات', 'shipments', 'create', 'إضافة الشحنات', 'Create Shipments', 'operations', false, 2910),
    ('shipments', 'update', 'تعديل الشحنات', 'shipments', 'update', 'تعديل الشحنات', 'Update Shipments', 'operations', false, 2920),
    ('shipments', 'delete', 'حذف الشحنات', 'shipments', 'delete', 'حذف الشحنات', 'Delete Shipments', 'operations', false, 2930),
    ('shipments', 'export', 'تصدير الشحنات', 'shipments', 'export', 'تصدير الشحنات', 'Export Shipments', 'operations', false, 2940),
    ('shipments', 'import', 'استيراد الشحنات', 'shipments', 'import', 'استيراد الشحنات', 'Import Shipments', 'operations', false, 2950),
    ('shipments', 'print', 'طباعة الشحنات', 'shipments', 'print', 'طباعة الشحنات', 'Print Shipments', 'operations', false, 2960),
    ('shipments', 'assign', 'إسناد الشحنات', 'shipments', 'assign', 'إسناد الشحنات', 'Assign Shipments', 'operations', false, 2970),
    ('shipments', 'cancel', 'إلغاء الشحنات', 'shipments', 'update', 'إلغاء الشحنات', 'Cancel Shipments', 'operations', false, 2980),
    ('shipments', 'update_status', 'تحديث حالة الشحنة', 'shipments', 'update', 'تحديث حالة الشحنة', 'Update Shipment Status', 'operations', false, 2990),
    ('shipments', 'view_all', 'عرض شحنات جميع الفروع', 'shipments', 'view', 'عرض شحنات جميع الفروع', 'View All Branches Shipments', 'operations', false, 3000),
    ('shipments', 'edit_cod', 'تعديل مبلغ التحصيل', 'shipments', 'update', 'تعديل مبلغ التحصيل', 'Edit COD Amount', 'operations', true, 3010),
    ('shipments', 'edit_fees', 'تعديل رسوم التوصيل', 'shipments', 'update', 'تعديل رسوم التوصيل', 'Edit Delivery Fees', 'operations', true, 3020),
    ('shipments', 'reschedule', 'إعادة جدولة الشحنة', 'shipments', 'update', 'إعادة جدولة الشحنة', 'Reschedule Shipment', 'operations', false, 3030),
    ('shipments', 'bulk_update', 'تحديث جماعي للشحنات', 'shipments', 'update', 'تحديث جماعي للشحنات', 'Bulk Update Shipments', 'operations', false, 3040),
    -- تتبع الشحنات
    ('shipment_tracking', 'view', 'عرض تتبع الشحنات', 'shipment_tracking', 'view', 'عرض تتبع الشحنات', 'View Shipment Tracking', 'operations', false, 3050),
    ('shipment_tracking', 'create', 'إضافة تتبع الشحنات', 'shipment_tracking', 'create', 'إضافة تتبع الشحنات', 'Create Shipment Tracking', 'operations', false, 3060),
    -- بيانات الشحن (المانيفست)
    ('manifests', 'view', 'عرض بيانات الشحن (المانيفست)', 'manifests', 'view', 'عرض بيانات الشحن (المانيفست)', 'View Manifests', 'operations', false, 3070),
    ('manifests', 'create', 'إضافة بيانات الشحن (المانيفست)', 'manifests', 'create', 'إضافة بيانات الشحن (المانيفست)', 'Create Manifests', 'operations', false, 3080),
    ('manifests', 'update', 'تعديل بيانات الشحن (المانيفست)', 'manifests', 'update', 'تعديل بيانات الشحن (المانيفست)', 'Update Manifests', 'operations', false, 3090),
    ('manifests', 'delete', 'حذف بيانات الشحن (المانيفست)', 'manifests', 'delete', 'حذف بيانات الشحن (المانيفست)', 'Delete Manifests', 'operations', false, 3100),
    ('manifests', 'export', 'تصدير بيانات الشحن (المانيفست)', 'manifests', 'export', 'تصدير بيانات الشحن (المانيفست)', 'Export Manifests', 'operations', false, 3110),
    ('manifests', 'print', 'طباعة بيانات الشحن (المانيفست)', 'manifests', 'print', 'طباعة بيانات الشحن (المانيفست)', 'Print Manifests', 'operations', false, 3120),
    ('manifests', 'assign', 'إسناد بيانات الشحن (المانيفست)', 'manifests', 'assign', 'إسناد بيانات الشحن (المانيفست)', 'Assign Manifests', 'operations', false, 3130),
    ('manifests', 'close', 'إقفال المانيفست', 'manifests', 'update', 'إقفال المانيفست', 'Close Manifest', 'operations', false, 3140),
    -- طلبات الاستلام
    ('pickup_requests', 'view', 'عرض طلبات الاستلام', 'pickup_requests', 'view', 'عرض طلبات الاستلام', 'View Pickup Requests', 'operations', false, 3150),
    ('pickup_requests', 'create', 'إضافة طلبات الاستلام', 'pickup_requests', 'create', 'إضافة طلبات الاستلام', 'Create Pickup Requests', 'operations', false, 3160),
    ('pickup_requests', 'update', 'تعديل طلبات الاستلام', 'pickup_requests', 'update', 'تعديل طلبات الاستلام', 'Update Pickup Requests', 'operations', false, 3170),
    ('pickup_requests', 'delete', 'حذف طلبات الاستلام', 'pickup_requests', 'delete', 'حذف طلبات الاستلام', 'Delete Pickup Requests', 'operations', false, 3180),
    ('pickup_requests', 'assign', 'إسناد طلبات الاستلام', 'pickup_requests', 'assign', 'إسناد طلبات الاستلام', 'Assign Pickup Requests', 'operations', false, 3190),
    ('pickup_requests', 'cancel', 'إلغاء طلبات الاستلام', 'pickup_requests', 'update', 'إلغاء طلبات الاستلام', 'Cancel Pickup Requests', 'operations', false, 3200),
    -- المرتجعات
    ('returns', 'view', 'عرض المرتجعات', 'returns', 'view', 'عرض المرتجعات', 'View Returns', 'operations', false, 3210),
    ('returns', 'create', 'إضافة المرتجعات', 'returns', 'create', 'إضافة المرتجعات', 'Create Returns', 'operations', false, 3220),
    ('returns', 'update', 'تعديل المرتجعات', 'returns', 'update', 'تعديل المرتجعات', 'Update Returns', 'operations', false, 3230),
    ('returns', 'delete', 'حذف المرتجعات', 'returns', 'delete', 'حذف المرتجعات', 'Delete Returns', 'operations', false, 3240),
    ('returns', 'export', 'تصدير المرتجعات', 'returns', 'export', 'تصدير المرتجعات', 'Export Returns', 'operations', false, 3250),
    ('returns', 'approve', 'اعتماد المرتجعات', 'returns', 'approve', 'اعتماد المرتجعات', 'Approve Returns', 'operations', false, 3260),
    -- إثباتات التسليم
    ('proof_of_delivery', 'view', 'عرض إثباتات التسليم', 'proof_of_delivery', 'view', 'عرض إثباتات التسليم', 'View Proof of Delivery', 'operations', false, 3270),
    ('proof_of_delivery', 'create', 'إضافة إثباتات التسليم', 'proof_of_delivery', 'create', 'إضافة إثباتات التسليم', 'Create Proof of Delivery', 'operations', false, 3280),
    -- مناطق التوصيل
    ('delivery_zones', 'view', 'عرض مناطق التوصيل', 'delivery_zones', 'view', 'عرض مناطق التوصيل', 'View Delivery Zones', 'operations', false, 3290),
    ('delivery_zones', 'create', 'إضافة مناطق التوصيل', 'delivery_zones', 'create', 'إضافة مناطق التوصيل', 'Create Delivery Zones', 'operations', false, 3300),
    ('delivery_zones', 'update', 'تعديل مناطق التوصيل', 'delivery_zones', 'update', 'تعديل مناطق التوصيل', 'Update Delivery Zones', 'operations', false, 3310),
    ('delivery_zones', 'delete', 'حذف مناطق التوصيل', 'delivery_zones', 'delete', 'حذف مناطق التوصيل', 'Delete Delivery Zones', 'operations', false, 3320),
    -- أنواع الخدمات
    ('service_types', 'view', 'عرض أنواع الخدمات', 'service_types', 'view', 'عرض أنواع الخدمات', 'View Service Types', 'operations', false, 3330),
    ('service_types', 'create', 'إضافة أنواع الخدمات', 'service_types', 'create', 'إضافة أنواع الخدمات', 'Create Service Types', 'operations', false, 3340),
    ('service_types', 'update', 'تعديل أنواع الخدمات', 'service_types', 'update', 'تعديل أنواع الخدمات', 'Update Service Types', 'operations', false, 3350),
    ('service_types', 'delete', 'حذف أنواع الخدمات', 'service_types', 'delete', 'حذف أنواع الخدمات', 'Delete Service Types', 'operations', false, 3360),
    -- قواعد التسعير
    ('pricing_rules', 'view', 'عرض قواعد التسعير', 'pricing_rules', 'view', 'عرض قواعد التسعير', 'View Pricing Rules', 'operations', false, 3370),
    ('pricing_rules', 'create', 'إضافة قواعد التسعير', 'pricing_rules', 'create', 'إضافة قواعد التسعير', 'Create Pricing Rules', 'operations', false, 3380),
    ('pricing_rules', 'update', 'تعديل قواعد التسعير', 'pricing_rules', 'update', 'تعديل قواعد التسعير', 'Update Pricing Rules', 'operations', false, 3390),
    ('pricing_rules', 'delete', 'حذف قواعد التسعير', 'pricing_rules', 'delete', 'حذف قواعد التسعير', 'Delete Pricing Rules', 'operations', false, 3400),
    -- حالات الشحنات
    ('shipment_statuses', 'view', 'عرض حالات الشحنات', 'shipment_statuses', 'view', 'عرض حالات الشحنات', 'View Shipment Statuses', 'operations', false, 3410),
    ('shipment_statuses', 'create', 'إضافة حالات الشحنات', 'shipment_statuses', 'create', 'إضافة حالات الشحنات', 'Create Shipment Statuses', 'operations', false, 3420),
    ('shipment_statuses', 'update', 'تعديل حالات الشحنات', 'shipment_statuses', 'update', 'تعديل حالات الشحنات', 'Update Shipment Statuses', 'operations', false, 3430),
    ('shipment_statuses', 'delete', 'حذف حالات الشحنات', 'shipment_statuses', 'delete', 'حذف حالات الشحنات', 'Delete Shipment Statuses', 'operations', false, 3440),
    -- المستودعات
    ('warehouses', 'view', 'عرض المستودعات', 'warehouses', 'view', 'عرض المستودعات', 'View Warehouses', 'operations', false, 3450),
    ('warehouses', 'create', 'إضافة المستودعات', 'warehouses', 'create', 'إضافة المستودعات', 'Create Warehouses', 'operations', false, 3460),
    ('warehouses', 'update', 'تعديل المستودعات', 'warehouses', 'update', 'تعديل المستودعات', 'Update Warehouses', 'operations', false, 3470),
    ('warehouses', 'delete', 'حذف المستودعات', 'warehouses', 'delete', 'حذف المستودعات', 'Delete Warehouses', 'operations', false, 3480),
    -- المركبات
    ('vehicles', 'view', 'عرض المركبات', 'vehicles', 'view', 'عرض المركبات', 'View Vehicles', 'fleet', false, 3490),
    ('vehicles', 'create', 'إضافة المركبات', 'vehicles', 'create', 'إضافة المركبات', 'Create Vehicles', 'fleet', false, 3500),
    ('vehicles', 'update', 'تعديل المركبات', 'vehicles', 'update', 'تعديل المركبات', 'Update Vehicles', 'fleet', false, 3510),
    ('vehicles', 'delete', 'حذف المركبات', 'vehicles', 'delete', 'حذف المركبات', 'Delete Vehicles', 'fleet', false, 3520),
    ('vehicles', 'export', 'تصدير المركبات', 'vehicles', 'export', 'تصدير المركبات', 'Export Vehicles', 'fleet', false, 3530),
    ('vehicles', 'assign', 'إسناد المركبات', 'vehicles', 'assign', 'إسناد المركبات', 'Assign Vehicles', 'fleet', false, 3540),
    -- صيانة المركبات
    ('vehicle_maintenance', 'view', 'عرض صيانة المركبات', 'vehicle_maintenance', 'view', 'عرض صيانة المركبات', 'View Vehicle Maintenance', 'fleet', false, 3550),
    ('vehicle_maintenance', 'create', 'إضافة صيانة المركبات', 'vehicle_maintenance', 'create', 'إضافة صيانة المركبات', 'Create Vehicle Maintenance', 'fleet', false, 3560),
    ('vehicle_maintenance', 'update', 'تعديل صيانة المركبات', 'vehicle_maintenance', 'update', 'تعديل صيانة المركبات', 'Update Vehicle Maintenance', 'fleet', false, 3570),
    ('vehicle_maintenance', 'delete', 'حذف صيانة المركبات', 'vehicle_maintenance', 'delete', 'حذف صيانة المركبات', 'Delete Vehicle Maintenance', 'fleet', false, 3580),
    ('vehicle_maintenance', 'export', 'تصدير صيانة المركبات', 'vehicle_maintenance', 'export', 'تصدير صيانة المركبات', 'Export Vehicle Maintenance', 'fleet', false, 3590),
    -- سجلات الوقود
    ('fuel_logs', 'view', 'عرض سجلات الوقود', 'fuel_logs', 'view', 'عرض سجلات الوقود', 'View Fuel Logs', 'fleet', false, 3600),
    ('fuel_logs', 'create', 'إضافة سجلات الوقود', 'fuel_logs', 'create', 'إضافة سجلات الوقود', 'Create Fuel Logs', 'fleet', false, 3610),
    ('fuel_logs', 'update', 'تعديل سجلات الوقود', 'fuel_logs', 'update', 'تعديل سجلات الوقود', 'Update Fuel Logs', 'fleet', false, 3620),
    ('fuel_logs', 'delete', 'حذف سجلات الوقود', 'fuel_logs', 'delete', 'حذف سجلات الوقود', 'Delete Fuel Logs', 'fleet', false, 3630),
    ('fuel_logs', 'export', 'تصدير سجلات الوقود', 'fuel_logs', 'export', 'تصدير سجلات الوقود', 'Export Fuel Logs', 'fleet', false, 3640),
    -- الأجهزة
    ('devices', 'view', 'عرض الأجهزة', 'devices', 'view', 'عرض الأجهزة', 'View Devices', 'fleet', false, 3650),
    ('devices', 'create', 'إضافة الأجهزة', 'devices', 'create', 'إضافة الأجهزة', 'Create Devices', 'fleet', false, 3660),
    ('devices', 'update', 'تعديل الأجهزة', 'devices', 'update', 'تعديل الأجهزة', 'Update Devices', 'fleet', false, 3670),
    ('devices', 'delete', 'حذف الأجهزة', 'devices', 'delete', 'حذف الأجهزة', 'Delete Devices', 'fleet', false, 3680),
    ('devices', 'export', 'تصدير الأجهزة', 'devices', 'export', 'تصدير الأجهزة', 'Export Devices', 'fleet', false, 3690),
    ('devices', 'assign', 'إسناد الأجهزة', 'devices', 'assign', 'إسناد الأجهزة', 'Assign Devices', 'fleet', false, 3700),
    -- التسويات
    ('settlements', 'view', 'عرض التسويات', 'settlements', 'view', 'عرض التسويات', 'View Settlements', 'finance', false, 3710),
    ('settlements', 'create', 'إضافة التسويات', 'settlements', 'create', 'إضافة التسويات', 'Create Settlements', 'finance', false, 3720),
    ('settlements', 'update', 'تعديل التسويات', 'settlements', 'update', 'تعديل التسويات', 'Update Settlements', 'finance', false, 3730),
    ('settlements', 'delete', 'حذف التسويات', 'settlements', 'delete', 'حذف التسويات', 'Delete Settlements', 'finance', false, 3740),
    ('settlements', 'export', 'تصدير التسويات', 'settlements', 'export', 'تصدير التسويات', 'Export Settlements', 'finance', false, 3750),
    ('settlements', 'approve', 'اعتماد التسويات', 'settlements', 'approve', 'اعتماد التسويات', 'Approve Settlements', 'finance', true, 3760),
    ('settlements', 'reject', 'رفض التسويات', 'settlements', 'approve', 'رفض التسويات', 'Reject Settlements', 'finance', false, 3770),
    ('settlements', 'print', 'طباعة التسويات', 'settlements', 'print', 'طباعة التسويات', 'Print Settlements', 'finance', false, 3780),
    ('settlements', 'pay', 'صرف التسويات', 'settlements', 'manage', 'صرف التسويات', 'Pay Settlements', 'finance', true, 3790),
    -- مبالغ التحصيل
    ('cod', 'view', 'عرض مبالغ التحصيل', 'cod', 'view', 'عرض مبالغ التحصيل', 'View COD Collections', 'finance', false, 3800),
    ('cod', 'export', 'تصدير مبالغ التحصيل', 'cod', 'export', 'تصدير مبالغ التحصيل', 'Export COD Collections', 'finance', false, 3810),
    ('cod', 'collect', 'تسجيل تحصيل', 'cod', 'create', 'تسجيل تحصيل', 'Record COD Collection', 'finance', false, 3820),
    -- توريد النقد
    ('cash_handovers', 'view', 'عرض توريد النقد', 'cash_handovers', 'view', 'عرض توريد النقد', 'View Cash Handovers', 'finance', false, 3830),
    ('cash_handovers', 'create', 'إضافة توريد النقد', 'cash_handovers', 'create', 'إضافة توريد النقد', 'Create Cash Handovers', 'finance', false, 3840),
    ('cash_handovers', 'update', 'تعديل توريد النقد', 'cash_handovers', 'update', 'تعديل توريد النقد', 'Update Cash Handovers', 'finance', false, 3850),
    ('cash_handovers', 'delete', 'حذف توريد النقد', 'cash_handovers', 'delete', 'حذف توريد النقد', 'Delete Cash Handovers', 'finance', false, 3860),
    ('cash_handovers', 'export', 'تصدير توريد النقد', 'cash_handovers', 'export', 'تصدير توريد النقد', 'Export Cash Handovers', 'finance', false, 3870),
    ('cash_handovers', 'confirm', 'تأكيد استلام النقد', 'cash_handovers', 'approve', 'تأكيد استلام النقد', 'Confirm Cash Handover', 'finance', true, 3880),
    -- محافظ التجار
    ('wallets', 'view', 'عرض محافظ التجار', 'wallets', 'view', 'عرض محافظ التجار', 'View Merchant Wallets', 'finance', false, 3890),
    ('wallets', 'export', 'تصدير محافظ التجار', 'wallets', 'export', 'تصدير محافظ التجار', 'Export Merchant Wallets', 'finance', false, 3900),
    ('wallets', 'adjust', 'تسوية رصيد المحفظة يدوياً', 'wallets', 'manage', 'تسوية رصيد المحفظة يدوياً', 'Adjust Wallet Balance', 'finance', true, 3910),
    -- الفواتير
    ('invoices', 'view', 'عرض الفواتير', 'invoices', 'view', 'عرض الفواتير', 'View Invoices', 'finance', false, 3920),
    ('invoices', 'create', 'إضافة الفواتير', 'invoices', 'create', 'إضافة الفواتير', 'Create Invoices', 'finance', false, 3930),
    ('invoices', 'update', 'تعديل الفواتير', 'invoices', 'update', 'تعديل الفواتير', 'Update Invoices', 'finance', false, 3940),
    ('invoices', 'delete', 'حذف الفواتير', 'invoices', 'delete', 'حذف الفواتير', 'Delete Invoices', 'finance', false, 3950),
    ('invoices', 'export', 'تصدير الفواتير', 'invoices', 'export', 'تصدير الفواتير', 'Export Invoices', 'finance', false, 3960),
    ('invoices', 'print', 'طباعة الفواتير', 'invoices', 'print', 'طباعة الفواتير', 'Print Invoices', 'finance', false, 3970),
    ('invoices', 'issue', 'إصدار الفواتير', 'invoices', 'approve', 'إصدار الفواتير', 'Issue Invoices', 'finance', false, 3980),
    -- المدفوعات
    ('payments', 'view', 'عرض المدفوعات', 'payments', 'view', 'عرض المدفوعات', 'View Payments', 'finance', false, 3990),
    ('payments', 'create', 'إضافة المدفوعات', 'payments', 'create', 'إضافة المدفوعات', 'Create Payments', 'finance', false, 4000),
    ('payments', 'update', 'تعديل المدفوعات', 'payments', 'update', 'تعديل المدفوعات', 'Update Payments', 'finance', false, 4010),
    ('payments', 'delete', 'حذف المدفوعات', 'payments', 'delete', 'حذف المدفوعات', 'Delete Payments', 'finance', false, 4020),
    ('payments', 'export', 'تصدير المدفوعات', 'payments', 'export', 'تصدير المدفوعات', 'Export Payments', 'finance', false, 4030),
    ('payments', 'refund', 'استرجاع المدفوعات', 'payments', 'manage', 'استرجاع المدفوعات', 'Refund Payments', 'finance', true, 4040),
    -- تقارير الموارد البشرية
    ('reports_hr', 'view', 'عرض تقارير الموارد البشرية', 'reports_hr', 'view', 'عرض تقارير الموارد البشرية', 'View HR Reports', 'reports', false, 4050),
    ('reports_hr', 'export', 'تصدير تقارير الموارد البشرية', 'reports_hr', 'export', 'تصدير تقارير الموارد البشرية', 'Export HR Reports', 'reports', false, 4060),
    -- تقارير الرواتب
    ('reports_payroll', 'view', 'عرض تقارير الرواتب', 'reports_payroll', 'view', 'عرض تقارير الرواتب', 'View Payroll Reports', 'reports', false, 4070),
    ('reports_payroll', 'export', 'تصدير تقارير الرواتب', 'reports_payroll', 'export', 'تصدير تقارير الرواتب', 'Export Payroll Reports', 'reports', false, 4080),
    -- تقارير التشغيل
    ('reports_operations', 'view', 'عرض تقارير التشغيل', 'reports_operations', 'view', 'عرض تقارير التشغيل', 'View Operations Reports', 'reports', false, 4090),
    ('reports_operations', 'export', 'تصدير تقارير التشغيل', 'reports_operations', 'export', 'تصدير تقارير التشغيل', 'Export Operations Reports', 'reports', false, 4100),
    -- التقارير المالية
    ('reports_finance', 'view', 'عرض التقارير المالية', 'reports_finance', 'view', 'عرض التقارير المالية', 'View Financial Reports', 'reports', false, 4110),
    ('reports_finance', 'export', 'تصدير التقارير المالية', 'reports_finance', 'export', 'تصدير التقارير المالية', 'Export Financial Reports', 'reports', false, 4120),
    -- الإشعارات
    ('notifications', 'view', 'عرض الإشعارات', 'notifications', 'view', 'عرض الإشعارات', 'View Notifications', 'communication', false, 4130),
    ('notifications', 'send', 'إرسال إشعارات للمستخدمين', 'notifications', 'create', 'إرسال إشعارات للمستخدمين', 'Send Notifications', 'communication', false, 4140),
    ('notifications', 'manage_templates', 'إدارة قوالب الإشعارات', 'notifications', 'manage', 'إدارة قوالب الإشعارات', 'Manage Notification Templates', 'communication', false, 4150),
    -- تذاكر الدعم
    ('support_tickets', 'view', 'عرض تذاكر الدعم', 'support_tickets', 'view', 'عرض تذاكر الدعم', 'View Support Tickets', 'communication', false, 4160),
    ('support_tickets', 'create', 'إضافة تذاكر الدعم', 'support_tickets', 'create', 'إضافة تذاكر الدعم', 'Create Support Tickets', 'communication', false, 4170),
    ('support_tickets', 'update', 'تعديل تذاكر الدعم', 'support_tickets', 'update', 'تعديل تذاكر الدعم', 'Update Support Tickets', 'communication', false, 4180),
    ('support_tickets', 'delete', 'حذف تذاكر الدعم', 'support_tickets', 'delete', 'حذف تذاكر الدعم', 'Delete Support Tickets', 'communication', false, 4190),
    ('support_tickets', 'export', 'تصدير تذاكر الدعم', 'support_tickets', 'export', 'تصدير تذاكر الدعم', 'Export Support Tickets', 'communication', false, 4200),
    ('support_tickets', 'assign', 'إسناد تذاكر الدعم', 'support_tickets', 'assign', 'إسناد تذاكر الدعم', 'Assign Support Tickets', 'communication', false, 4210),
    ('support_tickets', 'close', 'إغلاق تذاكر الدعم', 'support_tickets', 'update', 'إغلاق تذاكر الدعم', 'Close Support Tickets', 'communication', false, 4220)
ON CONFLICT (resource, action) DO UPDATE SET description = EXCLUDED.description, resource_group = EXCLUDED.resource_group, action_type = EXCLUDED.action_type, name_ar = EXCLUDED.name_ar, name_en = EXCLUDED.name_en, module = EXCLUDED.module, is_sensitive = EXCLUDED.is_sensitive, sort_order = EXCLUDED.sort_order;


-- ============================================================================
-- 🧰 3.8 استكمال آلي: مشغّلات التحديث، فهارس العلاقات، التدقيق، إشعارات الطلبات
-- ============================================================================
DO $$
DECLARE
    r record;
    v_name text;
BEGIN
    -- (أ) مشغّل updated_at لكل جدول لا يملكه
    FOR r IN
        SELECT c.table_name
        FROM information_schema.columns c
        JOIN information_schema.tables t ON t.table_schema = c.table_schema AND t.table_name = c.table_name AND t.table_type = 'BASE TABLE'
        WHERE c.table_schema = 'public' AND c.column_name = 'updated_at'
          AND NOT EXISTS (
              SELECT 1 FROM pg_trigger tg
              JOIN pg_proc p ON p.oid = tg.tgfoid
              WHERE tg.tgrelid = format('public.%I', c.table_name)::regclass
                AND NOT tg.tgisinternal AND p.proname = 'update_updated_at')
    LOOP
        EXECUTE format('CREATE TRIGGER %I BEFORE UPDATE ON public.%I FOR EACH ROW EXECUTE FUNCTION public.update_updated_at()',
                       left('trg_' || r.table_name, 51) || '_updated_at', r.table_name);
    END LOOP;

    -- (ب) فهرس لكل مفتاح أجنبي غير مفهرس (يسرّع الربط والحذف المتتالي)
    FOR r IN
        SELECT cl.relname AS table_name, att.attname AS column_name
        FROM pg_constraint con
        JOIN pg_class cl ON cl.oid = con.conrelid
        JOIN pg_namespace ns ON ns.oid = cl.relnamespace AND ns.nspname = 'public'
        JOIN pg_attribute att ON att.attrelid = con.conrelid AND att.attnum = con.conkey[1]
        WHERE con.contype = 'f' AND array_length(con.conkey, 1) = 1
          AND NOT EXISTS (
              SELECT 1 FROM pg_index i
              WHERE i.indrelid = con.conrelid AND i.indkey[0] = con.conkey[1] AND i.indpred IS NULL)
        GROUP BY cl.relname, att.attname
    LOOP
        v_name := 'idx_' || r.table_name || '_' || r.column_name;
        IF length(v_name) > 63 THEN
            v_name := left(v_name, 54) || '_' || left(md5(v_name), 8);
        END IF;
        EXECUTE format('CREATE INDEX IF NOT EXISTS %I ON public.%I (%I)', v_name, r.table_name, r.column_name);
    END LOOP;

    -- (ج) سجل التدقيق على الجداول الحساسة
    FOR r IN
        SELECT unnest(ARRAY[
            'companies', 'profiles', 'employees', 'representatives', 'merchants',
            'roles', 'role_permissions', 'user_roles', 'user_permissions',
            'salary_payments', 'payroll_runs', 'contracts', 'advance_requests', 'deductions', 'rewards',
            'settlements', 'cash_handovers', 'cod_collections', 'payments', 'invoices', 'wallet_transactions',
            'pricing_rules', 'company_settings', 'api_keys', 'webhooks'
        ]) AS table_name
    LOOP
        EXECUTE format('CREATE TRIGGER %I AFTER INSERT OR UPDATE OR DELETE ON public.%I FOR EACH ROW EXECUTE FUNCTION public.audit_row_change()',
                       'trg_' || r.table_name || '_audit', r.table_name);
    END LOOP;

    -- (د) إشعارات حالة الطلبات
    FOR r IN
        SELECT unnest(ARRAY[
            'leave_requests', 'hourly_leaves', 'advance_requests',
            'overtime_requests', 'resignations', 'attendance_corrections'
        ]) AS table_name
    LOOP
        EXECUTE format('CREATE TRIGGER %I AFTER INSERT OR UPDATE OF status ON public.%I FOR EACH ROW EXECUTE FUNCTION public.notify_request_status()',
                       'trg_' || r.table_name || '_notify', r.table_name);
    END LOOP;
END;
$$;

-- ============================================================================
-- 🔒 3.9 عزل بيانات الشركات (Row Level Security)
-- ============================================================================
-- كل شركة ترى بياناتها فقط. مالك قاعدة البيانات (حساب الخادم/الترحيل) يتجاوز
-- هذه القواعد، وأي حساب آخر يخضع لها بعد ضبط app.current_user_id.
DO $$
DECLARE
    r record;
BEGIN
    -- جداول مرجعية عامة: قراءة للجميع
    FOR r IN SELECT unnest(ARRAY['countries', 'states', 'cities', 'languages', 'currencies', 'permissions', 'subscription_plans']) AS t LOOP
        EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', r.t);
        EXECUTE format('CREATE POLICY reference_read ON public.%I FOR SELECT USING (true)', r.t);
    END LOOP;

    -- جداول الشركات: عزل تام حسب الشركة
    FOR r IN
        SELECT c.table_name AS t
        FROM information_schema.columns c
        JOIN information_schema.tables tb ON tb.table_schema = c.table_schema AND tb.table_name = c.table_name AND tb.table_type = 'BASE TABLE'
        WHERE c.table_schema = 'public' AND c.column_name = 'company_id'
    LOOP
        EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', r.t);
        IF r.t IN ('user_sessions', 'verification_codes', 'notification_deliveries', 'webhook_deliveries') THEN
            NULL;  -- للخادم فقط: بلا أي سياسة
        ELSIF r.t IN ('audit_logs', 'login_history') THEN
            EXECUTE format('CREATE POLICY tenant_read ON public.%I FOR SELECT USING (company_id = public.current_company_id() AND public.has_permission(''audit_logs'', ''view''))', r.t);
        ELSIF r.t = 'notifications' THEN
            EXECUTE 'CREATE POLICY own_read ON public.notifications FOR SELECT USING (recipient_id = public.current_app_user_id())';
            EXECUTE 'CREATE POLICY own_update ON public.notifications FOR UPDATE USING (recipient_id = public.current_app_user_id()) WITH CHECK (recipient_id = public.current_app_user_id())';
        ELSIF r.t IN ('user_devices', 'notification_preferences') THEN
            EXECUTE format('CREATE POLICY own_rows ON public.%I FOR ALL USING (profile_id = public.current_app_user_id()) WITH CHECK (profile_id = public.current_app_user_id() AND company_id = public.current_company_id())', r.t);
        ELSE
            EXECUTE format('CREATE POLICY tenant_isolation ON public.%I FOR ALL USING (company_id = public.current_company_id()) WITH CHECK (company_id = public.current_company_id())', r.t);
        END IF;
    END LOOP;

    ALTER TABLE public.companies ENABLE ROW LEVEL SECURITY;
    CREATE POLICY own_company_read ON public.companies FOR SELECT USING (id = public.current_company_id());
    CREATE POLICY own_company_update ON public.companies FOR UPDATE
        USING (id = public.current_company_id() AND public.has_permission('company', 'update'))
        WITH CHECK (id = public.current_company_id());
END;
$$;

-- الدوال الداخلية لا تُستدعى إلا من الخادم
REVOKE ALL ON FUNCTION public.create_notification(uuid, uuid, text, text, text, text, jsonb, text, uuid, text, uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.claim_notification_deliveries(integer) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.complete_notification_delivery(uuid, boolean, text, text, text, boolean) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.seed_company_defaults(uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.next_sequence_number(uuid, text, text) FROM PUBLIC;


COMMIT;

-- ✅ انتهى الملف
